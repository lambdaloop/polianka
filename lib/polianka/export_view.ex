defmodule Polianka.ExportView do
  @moduledoc """
  Files are a view (spec §4 rule 7): writes each topic's ledger, results and session reports as
  markdown under `export_dir/<topic>/`, read-only for agents and grep.

  Driven by committed appends (`EventStore.events_channel/0`): a topic is re-rendered at most
  once per `debounce_ms` after its last append. No scan at boot (§13a); `export/1` renders one
  topic on demand. Rendering and file writes run in a task under `Polianka.Tasks` with a
  timeout, never in this process's loop; a file is rewritten only when its content changed.
  Off unless `config :polianka, :export_dir` is set.
  """
  alias Polianka.Persist.Raw

  use GenServer
  require Logger

  # vsn 2: struct (vsn 1 was a plain map with the same keys)
  @vsn 2

  defmodule State do
    @moduledoc false
    @enforce_keys [:vsn, :dir, :debounce, :rows]
    defstruct [:vsn, :dir, :debounce, :rows, timers: %{}, running: %{}, again: MapSet.new()]
  end

  @debounce_ms 2_000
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

  defp migrate(%State{} = st), do: %{st | vsn: @vsn}
  defp migrate(st) when is_map(st), do: %{struct(State, st) | vsn: @vsn}

  @impl true
  def handle_call({:export, topic}, from, st) do
    # The render and its timeout run off-process and the task answers the caller, so one slow export
    # neither blocks the server nor serializes exports of other topics.
    timeout = Polianka.Config.get(:render_timeout_ms)
    {dir, rows} = {st.dir, st.rows}

    {:ok, _} =
      Task.Supervisor.start_child(Polianka.Tasks, fn -> GenServer.reply(from, export_now(dir, topic, rows, timeout)) end)

    {:noreply, st}
  end

  defp export_now(dir, topic, rows, timeout) do
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> render_topic(dir, topic, rows) end)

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
      ref = Process.send_after(self(), {:render, topic}, st.debounce)
      {:noreply, put_in(st.timers[topic], ref)}
    end
  end

  defp render(st, topic) do
    st = %{st | timers: Map.delete(st.timers, topic)}

    if Map.has_key?(st.running, topic) do
      {:noreply, %{st | again: MapSet.put(st.again, topic)}}
    else
      %Task{ref: ref, pid: pid} =
        Task.Supervisor.async_nolink(Polianka.Tasks, fn -> render_topic(st.dir, topic, st.rows) end)

      Process.put({:export_pid, ref}, pid)
      Process.send_after(self(), {:render_timeout, ref}, Polianka.Config.get(:render_timeout_ms))
      {:noreply, put_in(st.running[topic], ref)}
    end
  end

  defp task_result(st, ref, result) do
    Process.delete({:export_pid, ref})
    Process.demonitor(ref, [:flush])
    with {:error, e} <- result, do: Logger.warning("export view: #{inspect(e)}")
    {:noreply, done(st, ref)}
  end

  defp render_timeout(st, ref) do
    if Enum.any?(st.running, fn {_, r} -> r == ref end) do
      Logger.warning("export view render timed out; stopping it so the topic can render again")
      # a hung render would otherwise keep its topic "running" for ever: no later append could refresh it
      with pid when is_pid(pid) <- Process.delete({:export_pid, ref}),
           do: Task.Supervisor.terminate_child(Polianka.Tasks, pid)

      Process.demonitor(ref, [:flush])
      {:noreply, done(st, ref)}
    else
      {:noreply, st}
    end
  end

  defp resubscribe(st) do
    if Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) != :ok,
      do: Process.send_after(self(), :resubscribe, Polianka.PubSubSafe.retry_ms())

    {:noreply, st}
  end

  defp done(st, ref) do
    case Enum.find(st.running, fn {_, r} -> r == ref end) do
      {topic, _} ->
        st = %{st | running: Map.delete(st.running, topic)}

        if MapSet.member?(st.again, topic) do
          send(self(), {:render, topic})
          %{st | again: MapSet.delete(st.again, topic)}
        else
          st
        end

      nil ->
        st
    end
  end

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
        do: File.rm(Path.join(dir, name))

    :ok
  end

  defp list_md(dir) do
    case File.ls(dir) do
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
    if File.read(path) == {:ok, body} do
      false
    else
      File.mkdir_p!(Path.dirname(path))
      # a regenerable view: temp + rename so readers never see half a file, no fsync
      Raw.write_atomic!(:export, path, body)
      true
    end
  end
end
