defmodule Polianka.ExportView do
  @moduledoc """
  Files are a view (spec §4 rule 7): writes each topic's ledger, results and session reports as
  markdown under `export_dir/<topic>/`, read-only for agents and grep.

  Driven by committed appends (`EventStore.events_channel/0`): a topic is re-rendered at most
  once per `debounce_ms` after its last append. No scan at boot (§13a); `export/1` renders one
  topic on demand. Off unless `config :polianka, :export_dir` is set.

  A render must never slow the tool path (hub_send, hub_approve, ...), so it is isolated:

    * it runs in a task under this server's own `Task.Supervisor`, not the shared `Polianka.Tasks`
      the tool handlers park their slow work in, and its timeout kills it with `Process.exit/2`
      (no call into a shared supervisor);
    * at most `@max_running` renders run at once; other dirty topics wait in a queue (a topic is
      queued once however many appends it gets), so a burst of appends is load-shed into one render
      per topic instead of one task per append;
    * the task runs at low scheduler priority and does its file work through `Polianka.Fs` (the
      BEAM's single `file_server_2` serves every File call of the VM, a render's many reads, writes
      and renames saturated it) and without fsync (the export is regenerable);
    * a topic whose render timed out is re-rendered with a doubled delay (up to `@max_backoff_ms`),
      reset by its next success, so a file system that is too slow for the view is not hammered.

  A file is rewritten only when its content changed.
  """
  alias Polianka.Persist.Raw

  use GenServer
  require Logger

  # vsn 3: queue, backoff and sup (the render task supervisor) joined the struct
  # vsn 2: struct (vsn 1 was a plain map with the same keys)
  @vsn 3

  defmodule State do
    @moduledoc false
    @enforce_keys [:vsn, :dir, :debounce, :rows]
    defstruct [
      :vsn,
      :dir,
      :debounce,
      :rows,
      :sup,
      timers: %{},
      running: %{},
      again: MapSet.new(),
      queue: [],
      backoff: %{}
    ]
  end

  @debounce_ms 2_000
  @max_running 1
  @max_backoff_ms 300_000
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Render one topic now; returns `{:ok, [written relpaths]}`."
  def export(topic, server \\ __MODULE__),
    do: GenServer.call(server, {:export, topic}, Polianka.Config.get(:render_timeout_ms) + 5_000)

  @impl true
  def init(opts) do
    dir = Keyword.fetch!(opts, :dir)

    if Keyword.get(opts, :subscribe, true) and
         Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) != :ok,
       do: Process.send_after(self(), :resubscribe, Polianka.PubSubSafe.retry_ms())

    {:ok,
     %State{
       vsn: @vsn,
       sup: start_sup(),
       dir: dir,
       debounce: Keyword.get(opts, :debounce_ms, @debounce_ms),
       rows: Keyword.get(opts, :rows, &__MODULE__.topic_rows/2),
       timers: %{},
       running: %{},
       again: MapSet.new()
     }}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  # Any older state (a plain map of vsn 1, a vsn 2 struct without sup, queue or backoff): struct/2 fills the
  # missing keys with their defaults, and a sup is started when there is none, as init/1 does.
  defp migrate(st) do
    st = %{struct(State, st) | vsn: @vsn}
    if is_pid(st.sup), do: st, else: %{st | sup: start_sup()}
  end

  # linked to this server: the render tasks die with it, and the shared supervisors are never involved
  defp start_sup do
    {:ok, sup} = Task.Supervisor.start_link()
    sup
  end

  @doc "Queue and backoff state, for tests and the debug socket."
  def info(server \\ __MODULE__), do: GenServer.call(server, :info, 5_000)

  @impl true
  def handle_call(:info, _from, st),
    do: {:reply, %{running: Map.keys(st.running), queue: st.queue, backoff: st.backoff}, st}

  def handle_call({:export, topic}, from, st) do
    # The render and its timeout run off-process and the task answers the caller, so one slow export
    # neither blocks the server nor serializes exports of other topics.
    timeout = Polianka.Config.get(:render_timeout_ms)
    {sup, dir, rows} = {st.sup, st.dir, st.rows}

    {:ok, _} =
      Task.Supervisor.start_child(sup, fn -> GenServer.reply(from, export_now(sup, dir, topic, rows, timeout)) end)

    {:noreply, st}
  end

  defp export_now(sup, dir, topic, rows, timeout) do
    task = Task.Supervisor.async_nolink(sup, fn -> render_topic(dir, topic, rows) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, r} -> r
      {:exit, e} -> {:error, e}
      nil -> {:error, :timeout}
    end
  end

  @impl true
  def handle_info({:appended, topic, _evs}, st) when is_binary(topic), do: appended(st, topic)
  def handle_info({:render, topic}, st), do: render(st, topic)
  def handle_info({ref, result}, st) when is_reference(ref), do: task_result(st, ref, result)

  def handle_info({:DOWN, ref, :process, _, reason}, st) do
    Logger.warning("export view task died: #{inspect(reason)}")
    {:noreply, done(st, ref)}
  end

  def handle_info({:render_timeout, ref}, st), do: render_timeout(st, ref)
  def handle_info(:resubscribe, st), do: resubscribe(st)
  def handle_info(_, st), do: {:noreply, st}

  defp appended(st, topic) do
    if Map.has_key?(st.timers, topic) do
      {:noreply, st}
    else
      ref = Process.send_after(self(), {:render, topic}, max(st.debounce, Map.get(st.backoff, topic, 0)))
      {:noreply, put_in(st.timers[topic], ref)}
    end
  end

  defp render(st, topic) do
    st = %{st | timers: Map.delete(st.timers, topic)}

    cond do
      Map.has_key?(st.running, topic) -> {:noreply, %{st | again: MapSet.put(st.again, topic)}}
      map_size(st.running) >= @max_running -> {:noreply, enqueue(st, topic)}
      true -> {:noreply, start_render(st, topic)}
    end
  end

  defp enqueue(st, topic), do: if(topic in st.queue, do: st, else: %{st | queue: st.queue ++ [topic]})

  defp start_render(st, topic) do
    {dir, rows} = {st.dir, st.rows}

    %Task{ref: ref, pid: pid} =
      Task.Supervisor.async_nolink(st.sup, fn ->
        Process.flag(:priority, :low)
        render_topic(dir, topic, rows)
      end)

    Process.put({:export_pid, ref}, pid)
    Process.send_after(self(), {:render_timeout, ref}, Polianka.Config.get(:render_timeout_ms))
    put_in(st.running[topic], ref)
  end

  defp task_result(st, ref, result) do
    Process.delete({:export_pid, ref})
    Process.demonitor(ref, [:flush])

    st =
      case result do
        {:error, e} ->
          Logger.warning("export view: #{inspect(e)}")
          st

        _ ->
          case Enum.find(st.running, fn {_, r} -> r == ref end) do
            {topic, _} -> %{st | backoff: Map.delete(st.backoff, topic)}
            nil -> st
          end
      end

    {:noreply, done(st, ref)}
  end

  defp render_timeout(st, ref) do
    case Enum.find(st.running, fn {_, r} -> r == ref end) do
      {topic, _} ->
        Logger.warning("export view render timed out; stopping it so the topic can render again")
        # a hung render would otherwise keep its topic "running" for ever: no later append could refresh it.
        # A plain kill signal: no call into a supervisor that a busy tool path might also be using.
        with pid when is_pid(pid) <- Process.delete({:export_pid, ref}), do: Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        delay = min(max(Map.get(st.backoff, topic, 0), st.debounce) * 2, @max_backoff_ms)
        {:noreply, done(%{st | backoff: Map.put(st.backoff, topic, delay)}, ref)}

      nil ->
        {:noreply, st}
    end
  end

  defp resubscribe(st) do
    if Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) != :ok,
      do: Process.send_after(self(), :resubscribe, Polianka.PubSubSafe.retry_ms())

    {:noreply, st}
  end

  defp done(st, ref) do
    st =
      case Enum.find(st.running, fn {_, r} -> r == ref end) do
        {topic, _} ->
          st = %{st | running: Map.delete(st.running, topic)}

          if MapSet.member?(st.again, topic),
            do: again(%{st | again: MapSet.delete(st.again, topic)}, topic),
            else: st

        nil ->
          st
      end

    drain(st)
  end

  # start queued topics while there is room, oldest first
  defp drain(%State{queue: [topic | rest]} = st) when map_size(st.running) < @max_running,
    do: drain(start_render(%{st | queue: rest}, topic))

  defp drain(st), do: st

  # ------------------------------------------------------------------ rendering (pure + writes)

  @doc false
  def topic_rows(topic, table), do: Polianka.Topic.rows(topic, table, 10_000)

  @doc false
  def render_topic(dir, topic, rows_fun) do
    get = fn t ->
      case rows_fun.(topic, t) do
        {:ok, rows} when is_list(rows) -> rows
        _ -> []
      end
    end

    t = Enum.find(get.("topics"), &(&1["id"] == topic)) || %{"id" => topic}
    files = files(t, get.("sessions"), get.("ledger_entries"), get.("results"), get.("reports"), get.("report_blocks"))
    base = Path.join(dir, slug(t["name"] || topic))
    written = for {rel, body} <- files, write_if_changed(Path.join(base, rel), body), do: rel
    prune_stale(base, Enum.map(files, &elem(&1, 0)))
    {:ok, written}
  end

  # Reports that were renamed or removed leave their old .md behind; the export is a derived view, so drop them.
  defp prune_stale(base, keep) do
    for dir <- [base, Path.join(base, "reports")],
        name <- list_md(dir),
        rel = Path.relative_to(Path.join(dir, name), base),
        rel not in keep,
        do: Polianka.Fs.rm(Path.join(dir, name))

    :ok
  end

  defp list_md(dir) do
    case Polianka.Fs.ls(dir) do
      {:ok, names} -> Enum.filter(names, &String.ends_with?(&1, ".md"))
      _ -> []
    end
  end

  @doc "The export files of one topic as `[{relpath, markdown}]` (pure)."
  def files(topic, sessions, ledger, results, reports, blocks) do
    names = Map.new(sessions, &{&1["id"], &1["name"] || &1["id"]})
    title = topic["title"] || topic["name"] || topic["id"]
    report_files = report_files(reports, names, blocks)

    [
      {"README.md",
       "# #{title}\n\nGenerated by Polianka from the event store. Read-only: edits here are overwritten.\n\n" <>
         "- [ledger](ledger.md) (#{length(ledger)} entries)\n- [results](results.md) (#{length(results)})\n" <>
         Enum.map_join(report_files, "", fn {rel, _} -> "- [#{Path.basename(rel, ".md")}](#{rel})\n" end)},
      {"ledger.md", ledger_md(title, ledger)},
      {"results.md", results_md(title, results, names)}
      | report_files
    ]
  end

  defp report_files(reports, names, blocks) do
    blocks_by = Enum.group_by(blocks, & &1["session"])
    reports = Enum.filter(reports, &is_binary(&1["session"]))
    name = fn r -> names[r["session"]] || r["session"] end
    shared = Enum.frequencies_by(reports, &slug(name.(&1)))

    for r <- reports do
      n = name.(r)
      # two sessions with the same name must not overwrite each other's report
      file = if shared[slug(n)] > 1, do: "#{slug(n)}-#{slug(r["session"])}", else: slug(n)
      mine = Enum.sort_by(blocks_by[r["session"]] || [], &(&1["pos"] || 0))
      {"reports/#{file}.md", report_md(r, n, mine)}
    end
  end

  defp ledger_md(title, entries) do
    active = Enum.reject(entries, &(&1["status"] in ["superseded", "retracted", "rejected"]))

    body =
      active
      |> Enum.sort_by(&{&1["type"] || "", &1["ts"] || ""})
      |> Enum.group_by(&(&1["type"] || "note"))
      |> Enum.map_join("\n", fn {type, es} ->
        "## #{type}\n\n" <> Enum.map_join(es, "", &"- #{one_line(&1["text"])} [#{&1["id"]}]#{pin(&1)}\n")
      end)

    "# Ledger: #{title}\n\n#{length(active)} active of #{length(entries)} entries.\n\n" <> body
  end

  defp pin(%{"pinned" => p}) when p in [true, 1], do: " (pinned)"
  defp pin(_), do: ""

  defp results_md(title, results, names) do
    rows =
      results
      |> Enum.sort_by(&(&1["created_at"] || ""), :desc)
      |> Enum.map_join("", fn r ->
        key = if r["key"] in [true, 1], do: " **key**", else: ""

        "- #{r["created_at"] || ""} · #{names[r["node"]] || r["node"] || "?"} · #{r["status"] || "proposed"}#{key}: #{one_line(r["claim"])} [#{r["id"]}]\n"
      end)

    "# Results: #{title}\n\n" <> rows
  end

  defp report_md(r, name, blocks) do
    head = "# #{r["title"] || name}\n\n" <> if(r["subtitle"], do: "#{r["subtitle"]}\n\n", else: "")
    result = if r["result"] in [nil, ""], do: "", else: "**Result:** #{r["result"]}\n\n"
    head <> result <> Enum.map_join(blocks, "\n", &block_md/1)
  end

  defp block_md(b) do
    body = decode(b["body"])

    case {b["kind"], body} do
      {"text", %{} = m} -> if(m["title"], do: "## #{m["title"]}\n\n", else: "") <> "#{m["md"] || ""}\n"
      {"claim", %{} = m} -> "- #{m["label"] || "observed"}: #{m["text"]}\n"
      {"now", %{} = m} -> "**Now:** #{m["doing"] || ""}#{if m["next"], do: " · next: #{m["next"]}", else: ""}\n"
      {kind, %{} = m} -> "## #{m["title"] || kind}\n\n```json\n#{JSON.encode!(m)}\n```\n"
      {kind, other} -> "## #{kind}\n\n#{inspect(other)}\n"
    end
  end

  defp decode(b) when is_binary(b) do
    case JSON.decode(b) do
      {:ok, v} -> v
      _ -> b
    end
  end

  defp decode(b), do: b

  defp one_line(nil), do: ""
  defp one_line(s), do: s |> to_string() |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 300)

  @doc false
  def slug(s),
    do:
      s
      |> to_string()
      |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
      |> String.trim("-")
      |> case(
        do: (
          "" -> "untitled"
          x -> x
        )
      )

  defp write_if_changed(path, body) do
    if Polianka.Fs.read(path) == {:ok, body} do
      false
    else
      Polianka.Fs.mkdir_p!(Path.dirname(path))
      # a regenerable view: temp + rename so readers never see half a file, no fsync
      Raw.write_replace!(:export, path, body)
      true
    end
  end

  # a topic whose render was stopped for taking too long waits out its backoff before it renders again;
  # re-queueing it at once would rewrite the same files every timeout and keep the disk busy
  defp again(st, topic) do
    case Map.get(st.backoff, topic, 0) do
      0 -> enqueue(st, topic)
      _ when is_map_key(st.timers, topic) -> st
      ms -> put_in(st.timers[topic], Process.send_after(self(), {:render, topic}, ms))
    end
  end
end
