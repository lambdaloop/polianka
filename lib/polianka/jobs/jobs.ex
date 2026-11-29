defmodule Polianka.Jobs do
  @moduledoc """
  Per-node jcode job tracker (jcode-map.ts host timers): resync every 10 s from bg status files and swarm
  snapshots, tail outputs every 5 s, and publish changed rows through `emit.("subagent.updated", node, row, nil)`.

  opts: `node` (session id), `jcode_home`, `tmpdir`, `emit` (4-arity), `now` (0-arity ms), `resync_ms`, `tail_ms`,
  `name`, `on_rows` (1-arity, gets the host rows after a change).
  """
  use GenServer
  alias Polianka.Jobs.{Core, Sources, Transcript}

  @vsn 2

  defmodule State do
    @moduledoc false
    # vsn 2: struct (vsn 1 was a plain map; its older shapes lacked prints, live, reconciled_at, env, msg_seen,
    # msg_sent, resolve, jsid)
    @enforce_keys [:node, :jobs]
    defstruct [
      :node,
      :home,
      :tmp,
      :emit,
      :on_rows,
      :now,
      :resolve,
      :jsid,
      :jobs,
      :live,
      resync_ms: 10_000,
      tail_ms: 5_000,
      env: %{},
      prints: %{},
      reconciled_at: 0,
      msg_seen: %{},
      msg_sent: MapSet.new()
    ]
  end

  @opts_schema [
    name: [type: :any],
    node: [type: :string, required: true, doc: "owner node id"],
    jcode_home: [type: {:or, [:string, nil]}],
    tmpdir: [type: {:or, [:string, nil]}],
    emit: [type: {:or, [{:fun, 4}, nil]}],
    on_rows: [type: :any, doc: "{m, f, a} or fun called with the new rows"],
    now: [type: {:or, [{:fun, 0}, nil]}],
    resync_ms: [type: {:or, [:pos_integer, nil]}],
    tail_ms: [type: {:or, [:pos_integer, nil]}],
    env: [type: :any],
    resolve: [type: :any],
    jsid: [type: :any]
  ]

  @doc false
  def opts_schema, do: @opts_schema

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  def rows(s), do: GenServer.call(s, :rows, 5_000)
  def progress(s, f), do: GenServer.cast(s, {:progress, f})
  def resync(s), do: GenServer.call(s, :resync, 5_000)

  @doc "R49 subagent_pull: a page of host row `id`'s transcript (`swarm:<sid>`) or log tail (`bg:<id>`)."
  def pull(s, id, opts \\ []), do: GenServer.call(s, {:pull, id, opts}, 5_000)

  # defaults are external captures: they live in state across hot loads
  @doc false
  def noop_emit(_, _, _, _), do: :ok
  @doc false
  def now_ms, do: System.system_time(:millisecond)

  @impl true
  def init(o) do
    o = Polianka.Opts.validate!(o, @opts_schema)

    st = %State{
      node: Keyword.fetch!(o, :node),
      home: o[:jcode_home] || Path.join(System.user_home!(), ".jcode"),
      tmp: o[:tmpdir] || System.tmp_dir!(),
      emit: o[:emit] || (&__MODULE__.noop_emit/4),
      on_rows: o[:on_rows],
      now: o[:now] || (&__MODULE__.now_ms/0),
      resync_ms: o[:resync_ms] || 10_000,
      tail_ms: o[:tail_ms] || 5_000,
      env: o[:env] || System.get_env(),
      resolve: o[:resolve],
      jsid: o[:jsid],
      jobs: Core.new()
    }

    Process.send_after(self(), :resync, 0)
    Process.send_after(self(), :tails, st.tail_ms)
    {:ok, st}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  # a tracker from before `resolve` existed learns it from its session's feed (`:learn`)
  defp migrate(st) when is_map(st), do: State |> struct(Map.put_new(st, :resolve, :learn))

  @impl true
  def handle_call(:rows, _f, st), do: {:reply, Core.rows(st.jobs), st}

  def handle_call(:resync, _f, st),
    do:
      (
        st = do_resync(st)
        {:reply, Core.rows(st.jobs), st}
      )

  def handle_call({:pull, id, opts}, _f, st), do: {:reply, do_pull(st, id, opts), st}

  @impl true
  def handle_cast({:progress, f}, st), do: {:noreply, publish(%{st | jobs: Core.on_progress(st.jobs, f, st.now.())})}

  @impl true
  def handle_info(:resync, st) do
    Process.send_after(self(), :resync, st.resync_ms)
    {:noreply, do_resync(st)}
  end

  def handle_info(:tails, st) do
    Process.send_after(self(), :tails, st.tail_ms)
    jobs = Enum.reduce(Core.tail_ids(st.jobs), st.jobs, &Core.set_tail(&2, &1, Sources.tail_line(st.tmp, &1)))
    {:noreply, publish(%{st | jobs: jobs})}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp do_resync(st) do
    st = resolve(st)
    t = st.now.()
    loaded = Sources.loaded_sessions(st.home)
    me = Enum.reject([st.node, st.jsid], &is_nil/1)

    members =
      Sources.swarm_members(st.home, st.env)
      |> Enum.filter(&(&1["report_back_to_session_id"] in me and &1["session_id"] not in me))
      |> Enum.map(
        &%{
          "session_id" => &1["session_id"],
          "parent_session_id" => st.node,
          "swarm_status" => &1["status"],
          "agent_label" => &1["task_label"] || &1["friendly_name"]
        }
      )

    jobs = Core.on_sessions(st.jobs, st.node, members, loaded, t)

    jobs =
      case Sources.bg_status_files(st.tmp, me) do
        {:ok, files} -> Core.on_bg_files(jobs, st.node, files, Sources.bg_pid_alive(loaded), t, loaded != nil)
        :error -> jobs
      end

    st |> Map.put(:jobs, jobs) |> publish() |> emit_messages()
  end

  # the session's current jcode home / private tmp / jcode session id (a relaunch can move them)
  defp resolve(%{resolve: {m, f, a}} = st) do
    case Polianka.Safe.run(:jobs_resolve, fn -> apply(m, f, a) end, nil) do
      %{} = p ->
        st
        |> put_if(:home, p[:home])
        |> put_if(:tmp, p[:tmp])
        |> put_if(:jsid, p[:jsid])
        |> put_if(:env, p[:env])

      _ ->
        st
    end
  end

  # it stops reading ~/.jcode and the shared /tmp once the feed is up; without a feed yet it keeps asking
  defp resolve(%{resolve: :learn} = st) do
    if Polianka.Edge.Runtime.JobsFeed.whereis(st.node),
      do: resolve(%{st | resolve: {Polianka.Edge.Runtime.JobsFeed, :paths, [Polianka.Session.Server, st.node]}}),
      else: st
  end

  defp resolve(st), do: st

  defp call_on_rows({m, f, a}, rows), do: safe(fn -> apply(m, f, a ++ [rows]) end)
  defp call_on_rows(f, rows) when is_function(f, 1), do: safe(fn -> f.(rows) end)
  defp call_on_rows(_, _), do: :ok

  # a closure from purged code raises :badfun: the rows still went out, only the work snapshot is skipped
  defp safe(f) do
    f.()
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp put_if(st, _k, nil), do: st
  defp put_if(st, k, v), do: Map.put(st, k, v)

  # C21: parent <-> swarm member traffic read from the member's jcode session files, once per entry id
  defp emit_messages(st) do
    rows = Core.rows(st.jobs)
    forget_gone(st, rows) |> emit_rows(rows)
  end

  # msg_seen and msg_sent only matter while the swarm row exists, but a row that comes back (a job table
  # reload) would emit all its old messages again: keep the tracking of vanished rows until it grows past
  # @msg_track_cap entries, then drop what belongs to rows that are gone
  @msg_track_cap 2_000

  @doc false
  def forget_gone(st, rows, cap \\ @msg_track_cap) do
    if MapSet.size(st.msg_sent) + map_size(st.msg_seen) <= cap do
      st
    else
      live = MapSet.new(rows, & &1["id"])

      %{
        st
        | msg_seen: Map.filter(st.msg_seen, fn {sid, _} -> MapSet.member?(live, sid) end),
          msg_sent:
            MapSet.filter(st.msg_sent, fn {hid, _} ->
              MapSet.member?(live, String.replace_prefix(hid, "swarm:", ""))
            end)
      }
    end
  end

  defp emit_rows(st, rows) do
    Enum.reduce(rows, st, fn r, st ->
      sid = r["id"]
      mt = r["kind"] == "swarm" && Transcript.mtime(st.home, sid)

      if !mt or Map.get(st.msg_seen, sid) == mt do
        st
      else
        hid = "swarm:#{sid}"
        ms = Transcript.parent_messages(Transcript.messages(st.home, sid), name: r["name"] || sid)

        sent = Enum.reduce(ms, st.msg_sent, &emit_message(st, hid, &1, &2))

        %{st | msg_sent: sent, msg_seen: Map.put(st.msg_seen, sid, mt)}
      end
    end)
  end

  defp emit_message(st, hid, m, sent) do
    key = {hid, m["entry_id"]}

    if MapSet.member?(sent, key) do
      sent
    else
      payload = Map.merge(m, %{"node" => st.node, "subagent" => hid})
      st.emit.("subagent.message", st.node, payload, nil)
      MapSet.put(sent, key)
    end
  end

  defp do_pull(st, hid, opts) do
    {kind, id} =
      case String.split(to_string(hid), ":", parts: 2) do
        [k, i] -> {k, i}
        _ -> {nil, hid}
      end

    row = Enum.find(Core.rows(st.jobs), &(&1["id"] == id and (kind == nil or &1["kind"] == kind)))

    cond do
      row == nil ->
        {:error, :no_such_subagent}

      row["kind"] == "bg" ->
        path = Path.join([st.tmp, "jcode-bg-tasks", id <> ".output"])

        log =
          if Regex.match?(~r/^[A-Za-z0-9_-]{1,64}$/, id),
            do: Polianka.Watches.Core.read_log_tail(path, 20_000),
            else: ""

        {:ok, %{"kind" => "task", "log" => log, "path" => path, "bytes" => byte_size(log), "status" => row["status"]}}

      true ->
        page =
          Polianka.Root.EdgeCmds.page(
            Transcript.entries(Transcript.messages(st.home, id)),
            opts[:since],
            opts[:max_bytes] || 256 * 1024
          )

        {:ok, Map.merge(page, %{"kind" => "agent", "status" => row["status"]})}
    end
  end

  defp publish(st) do
    rows = Enum.map(Core.rows(st.jobs), &Core.host_row(st.node, &1))
    {changed, prints} = Core.diff(rows, st.prints, st.now.())
    t = st.now.()
    for r <- changed, do: st.emit.("subagent.updated", st.node, Map.put(r, "at", t), nil)
    # C39: the owner's outstanding-work snapshot follows the rows (TS children.refreshWork)
    if changed != [], do: call_on_rows(Map.get(st, :on_rows), rows)
    live = rows |> Enum.filter(&(&1["status"] in ["running", "idle"])) |> Enum.map(& &1["id"]) |> Enum.sort()

    st =
      if live != st.live or t - st.reconciled_at >= 300_000 do
        st.emit.(
          "subagent.reconcile",
          st.node,
          %{"node" => st.node, "live" => live, "at" => t, "reason" => "no longer running in jcode"},
          nil
        )

        %{st | live: live, reconciled_at: t}
      else
        st
      end

    %{st | prints: prints}
  end
end
