defmodule Polianka.TopicNode.CliSocket do
  @moduledoc """
  `cli.sock`: the topic node's local control socket (mode 0600, in the topic's directory).

  One request per connection: a JSON line `{"verb": ...}`, answered by one JSON line
  `{"ok": true, ...}` or `{"ok": false, "error": "..."}`, then the connection closes. The node has no
  distribution, so this socket is how `bin/polianka`, `bin/polianka-node` and `pjcode` reach it.

  Verbs:

    * `ping`: `{"ok": true, "pong": true}`
    * `status`: topic, os pid, release sha, mode, session counts, holders, head_seq
    * `attach` `{"pid": P, "kind": "tui"|"headless"}`: register a holder and renew the root lease
    * `detach` `{"pid": P}`: drop a holder; the last one gone closes the topic and ends the node (D2)
    * `close`: close the topic's sessions, then end the node
    * `stop`: end the node, leaving daemons running for the next `pjcode` to adopt
    * `op` `{"cmd": {...}}`: any runtime command, with the topic forced to this node's topic
    * `hot_load` `{"script", "new_ebin", "mods", "apply", "new_structs", "release"}`: run scripts/hot_load.exs in
      this node (scripts/node-hot-load.sh sends it), answer `{"ok": true, "result": "{:ok, loaded}" | "{:restart, why}"}`;
      a load that went through also pins `release` (`Polianka.TopicNode.Holders.pin_release/3`)
    * `page` `{"call": base64 ETF}`: one read or send of the machine's pages endpoint, run on this node's store
      (`Polianka.Machine.Pages.Node`), answered `{"ok": true, "term": base64 ETF}`
    * `backup` `{"dest"?}`: a verified copy of this node's own store (`Polianka.EventStore.snapshot/3`), by default
      `<topic dir>/backups/records-<UTC stamp>.db`; a `dest` outside the topic dir is refused. Answers
      `{"ok": true, "path", "events", "bytes"}` (`Polianka.Records.Backup`)

  A stale socket (nothing accepts on it) is removed at start; a live one means another node owns the
  topic and this one does not start (`:ignore`).
  """
  use GenServer
  require Logger

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.SessionTable
  alias Polianka.EventStore.Reader
  alias Polianka.Topic.Store
  alias Polianka.TopicNode.Boot
  alias Polianka.TopicNode.HalfLoad
  alias Polianka.TopicNode.Holders
  alias Polianka.TopicNode.VmInfo

  @max_request 256 * 1_048_576
  @live ~w(live starting)
  @call_timeout 15_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The holders now registered: `%{pid_string => %{kind, since}}`."
  def holders(server \\ __MODULE__), do: GenServer.call(server, :holders, @call_timeout)

  @doc "Drop a holder as the `detach` verb does: the last one gone closes the topic and ends the node."
  def drop_holder(server \\ __MODULE__, pid), do: GenServer.call(server, {:holder, :del, pid}, @call_timeout)

  @doc "Close the topic's sessions and end the node, as the `close` verb does."
  def close(server \\ __MODULE__), do: GenServer.call(server, {:finish, :close}, @call_timeout)

  @doc "Handle one decoded request; the socket handler's whole job, callable without a socket."
  def dispatch(server \\ __MODULE__, req) when is_map(req) do
    %{ctx: ctx} = snap = GenServer.call(server, :snapshot, @call_timeout)
    verb(req, server, ctx, snap)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    cfg = Keyword.fetch!(opts, :cfg)
    p = Boot.paths(cfg)

    st = %{
      cfg: cfg,
      id: cfg[:id],
      runtime: Keyword.get(opts, :runtime, Runtime),
      records: Keyword.get(opts, :records_store, Polianka.EventStore),
      path: p.cli_sock,
      holders: %{},
      stop: cfg[:stop_fun] || (&System.stop/1),
      closing: false,
      acceptor: nil,
      ls: nil
    }

    with :ok <- ensure_dir(Path.dirname(st.path)),
         :ok <- clear_stale(st.path),
         {:ok, ls} <- listen(st.path) do
      File.chmod(st.path, 0o600)
      me = self()
      {:ok, acceptor} = Task.Supervisor.start_child(Polianka.Tasks, fn -> accept_loop(ls, me) end)
      Logger.info("topic node #{st.id}: cli.sock listening on #{st.path}")
      Process.monitor(acceptor)
      {:ok, %{st | ls: ls, acceptor: acceptor}}
    else
      {:error, reason} ->
        Logger.error("topic node #{st.id}: cli.sock not listening on #{st.path}: #{inspect(reason)}")
        :ignore
    end
  end

  @impl true
  # while an open is in flight (the manager can take tens of seconds to start) its TUI has no presence file yet:
  # its holders count as just attached, so the holder check does not close the topic under the open
  def handle_call(:holders, _from, st) do
    if Map.get(st, :opening, 0) > 0,
      do: {:reply, restamp(st.holders), st},
      else: {:reply, st.holders, st}
  end

  # an open ended: the presence grace of the TUI holders starts now (the launcher writes its file after the reply)
  # a closing node takes no new open (topic_open.qnt CLOSING_RETRY): the launcher retries on the next node
  def handle_call({:opening, 1}, _from, %{closing: true} = st), do: {:reply, :closing, st}

  def handle_call({:opening, d}, _from, st) do
    n = max(Map.get(st, :opening, 0) + d, 0)
    holders = if d < 0, do: restamp(st.holders), else: st.holders
    {:reply, n, Map.put(%{st | holders: holders}, :opening, n)}
  end

  def handle_call(:snapshot, _from, st) do
    {:reply, %{ctx: ctx(st), holders: st.holders, closing: st.closing}, st}
  end

  def handle_call({:holder, :add, _pid, _kind}, _from, %{closing: true} = st), do: {:reply, :closing, st}

  def handle_call({:holder, :add, pid, kind}, _from, st) do
    holders = if pid, do: Map.put_new(st.holders, pid, %{"kind" => kind, "since" => now()}), else: st.holders
    {:reply, map_size(holders), %{st | holders: holders}}
  end

  # the last holder gone closes the topic and ends the node (D2)
  def handle_call({:holder, :del, pid}, _from, st) do
    holders = Map.delete(st.holders, pid)
    last? = holders == %{} and not st.closing
    {:reply, %{"holders" => map_size(holders), "closing" => last?}, finish(%{st | holders: holders}, last? && :close)}
  end

  def handle_call({:finish, mode}, _from, st), do: {:reply, :ok, finish(st, mode)}

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, reason}, %{acceptor: pid} = st), do: {:stop, {:acceptor, reason}, st}
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, st), do: {:noreply, st}
  def handle_info({:EXIT, _pid, _reason}, st), do: {:noreply, st}
  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    if st.ls, do: :gen_tcp.close(st.ls)
    File.rm(st.path)
    :ok
  end

  defp ctx(st), do: %{id: st.id, runtime: st.runtime, cfg: st.cfg, records: st.records}

  # ------------------------------------------------------------ verbs (run in the connection's task, not the server)

  defp verb(%{"verb" => "ping"}, _srv, _ctx, _snap), do: %{"ok" => true, "pong" => true}
  defp verb(%{"verb" => "status"}, _srv, ctx, snap), do: status(ctx, snap)

  defp verb(%{"verb" => "attach"}, _srv, _ctx, %{closing: true}), do: closing_reply()

  defp verb(%{"verb" => "attach"} = req, srv, ctx, _snap), do: attach(req, srv, ctx)

  defp verb(%{"verb" => "detach"} = req, srv, _ctx, _snap) do
    Map.put(GenServer.call(srv, {:holder, :del, pid_of(req)}, @call_timeout), "ok", true)
  end

  defp verb(%{"verb" => "close"}, srv, _ctx, _snap) do
    GenServer.call(srv, {:finish, :close}, @call_timeout)
    %{"ok" => true, "closing" => true}
  end

  defp verb(%{"verb" => "stop"}, srv, _ctx, _snap) do
    GenServer.call(srv, {:finish, :stop}, @call_timeout)
    %{"ok" => true, "stopping" => true}
  end

  defp verb(%{"verb" => "open"}, _srv, _ctx, %{closing: true}), do: closing_reply()

  defp verb(%{"verb" => "open", "cwd" => _} = req, srv, ctx, _snap), do: opening(req, srv, ctx)

  defp verb(%{"verb" => "op", "cmd" => cmd}, _srv, ctx, _snap) when is_map(cmd) do
    cmd = cmd |> Map.put("topic", ctx.id) |> Map.put_new("actor", "cli") |> Map.put_new("via", "cli")

    if Polianka.Records.Message.recordable?(cmd) and
         Polianka.TopicLink.Forward.message_route(ctx.records, ctx.id) == :records,
       do: record_op(cmd, ctx),
       else: Map.put(Polianka.Records.Requests.Gate.handle(cmd, &Runtime.handle(ctx.runtime, &1)), "ok", true)
  end

  defp verb(%{"verb" => "topic_op", "args" => args} = req, _srv, ctx, _snap) when is_list(args),
    do: topic_op(args, Map.take(req, ["actor", "by"]), ctx)

  defp verb(%{"verb" => "hot_load", "script" => s, "new_ebin" => e, "mods" => m} = req, _srv, ctx, _snap)
       when is_binary(s) and is_binary(e) and is_list(m),
       do: hot_load(req, ctx)

  defp verb(%{"verb" => "page", "call" => c}, _srv, ctx, _snap) when is_binary(c),
    do: Polianka.Machine.Pages.Node.verb(c, ctx.id)

  defp verb(%{"verb" => "backup"} = req, _srv, ctx, _snap), do: backup(req, ctx)

  defp verb(%{"verb" => v}, _srv, _ctx, _snap), do: %{"ok" => false, "error" => "unknown verb #{inspect(v)}"}
  defp verb(_req, _srv, _ctx, _snap), do: %{"ok" => false, "error" => "bad request"}

  defp attach(req, srv, ctx) do
    pid = pid_of(req)
    kind = if req["kind"] == "headless", do: "headless", else: "tui"
    reply = Runtime.handle(ctx.runtime, op(ctx, "topic_attach", %{"args" => %{"topic" => ctx.id, "pid" => pid}}))

    case GenServer.call(srv, {:holder, :add, pid, kind}, @call_timeout) do
      :closing -> closing_reply()
      n -> Map.merge(%{"ok" => reply["accepted"] != false, "holders" => n}, Map.take(reply, ["error"]))
    end
  end

  defp opening(req, srv, ctx) do
    case GenServer.call(srv, {:opening, 1}, @call_timeout) do
      :closing ->
        closing_reply()

      _ ->
        try do
          open(req, ctx)
        after
          GenServer.call(srv, {:opening, -1}, @call_timeout)
        end
    end
  end

  # `Polianka.Records.Backup`: only this node can read topic.db (it holds the file's exclusive lock), so
  # the copy is taken here, with VACUUM INTO on a read connection while the writer keeps committing
  defp backup(req, ctx) do
    dir = Path.expand(Boot.paths(ctx.cfg).dir)
    dest = Path.expand(req["dest"] || Path.join([dir, "backups", "records-#{stamp()}.db"]))

    with :ok <- inside(dest, dir),
         :ok <- private_dir(Path.dirname(dest)),
         {:ok, info} <- Polianka.EventStore.snapshot(ctx.records, dest) do
      Logger.info("topic node #{ctx.id}: backup #{info.path}: #{info.events} events, #{info.bytes} bytes")
      %{"ok" => true, "path" => info.path, "events" => info.events, "bytes" => info.bytes}
    else
      {:error, why} -> %{"ok" => false, "error" => "backup: #{inspect(why, limit: 5)}"}
    end
  end

  defp inside(dest, dir),
    do: if(String.starts_with?(dest, dir <> "/"), do: :ok, else: {:error, {:dest_outside_topic_dir, dest}})

  defp private_dir(dir) do
    with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
  end

  defp stamp, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> Calendar.strftime("%Y%m%dT%H%M%S.%fZ")

  # The hub's hot load, run in this node: the same script and decision (scripts/hot_load.exs), no post-load watch.
  # `new_structs` comes as JSON `{"Elixir.Mod": ["key", ...]}` (null = unknown).
  defp hot_load(req, ctx) do
    apply? = req["apply"] == true

    case HalfLoad.check(ctx.id, apply?) do
      :ok ->
        eval_hot_load(req, ctx, apply?)

      {:error, msg} ->
        Logger.warning("topic node #{ctx.id}: hot load refused: #{msg}")
        %{"ok" => false, "error" => msg}
    end
  rescue
    e ->
      Logger.error("topic node #{ctx.id}: hot load raised: " <> Exception.format(:error, e, __STACKTRACE__))
      %{"ok" => false, "error" => Exception.message(e)}
  end

  # The script loads its decision modules before it decides, so once it runs with `apply`, a raise or any answer
  # but {:ok, _} (a "needs a restart") can leave this VM half-loaded: mark the node, which then refuses applied loads.
  defp eval_hot_load(req, ctx, apply?) do
    src = File.read!(req["script"])

    binding = [
      new_ebin: String.to_charlist(req["new_ebin"]),
      mods: req["mods"],
      apply: apply?,
      new_structs: new_structs(req["new_structs"]),
      watch_s: 0
    ]

    {out, _} =
      try do
        Code.eval_string(src, binding)
      rescue
        e ->
          if apply?, do: HalfLoad.mark(ctx.id, Exception.message(e))
          reraise e, __STACKTRACE__
      end

    if apply? and not match?({:ok, _}, out),
      do: HalfLoad.mark(ctx.id, "the load answered #{inspect(out, limit: 5)}")

    pinned = apply? and match?({:ok, _}, out) and is_binary(req["release"]) and pin(ctx, req["release"])
    Logger.info("topic node #{ctx.id}: hot load: #{inspect(out, limit: 50)}, pinned: #{inspect(pinned)}")
    %{"ok" => true, "result" => inspect(out, limit: 100_000, width: 200), "pinned" => pinned}
  end

  # module and key names of our own new release (from scripts/node-hot-load.sh): a new key has no atom here yet
  # credo:disable-for-lines:2 Credo.Check.Warning.UnsafeToAtom
  defp new_structs(m) when is_map(m),
    do: Map.new(m, fn {mod, keys} -> {String.to_atom(mod), Enum.map(keys, &String.to_atom/1)} end)

  defp new_structs(_), do: nil

  defp pin(ctx, release) do
    Holders.pin_release(ctx.cfg[:holders] || Holders, release, ctx.cfg[:topics_dir])
  catch
    :exit, reason ->
      Logger.warning("topic node #{ctx.id}: release #{release} not pinned: #{inspect(reason, limit: 3)}")
      false
  end

  # the TUI argv of the topic's manager, as `polianka topic open` answers on the live node (never creates a topic)
  defp open(%{"cwd" => cwd} = req, ctx) do
    api = ctx.cfg[:open_api] || Polianka.TopicNode.OpenApi

    case Polianka.CLI.Open.run(req["slug"], cwd, req["env"] || %{}, api: api) do
      {:exec, argv} -> %{"ok" => true, "exec" => argv}
      {:retry, msg} -> %{"ok" => false, "retry" => true, "error" => msg}
      {:error, msg} -> %{"ok" => false, "error" => msg}
    end
  end

  # the node is closing its topic and will exit: the launcher waits for it to go and opens on a fresh node
  defp closing_reply,
    do: %{
      "ok" => false,
      "retry" => true,
      "closing" => true,
      "error" => "polianka: the topic node is closing; try again"
    }

  # `polianka topic rename|undo rename|preview rename-undo` of this node's own topic (bin/polianka-node rename),
  # run here because the topic's events live in this node's topic.db. The request's `"actor"`/`"by"` say whose rename it
  # is (a manager's, else Lili's) for its `topic_meta` record.
  defp topic_op(args, actor, ctx) do
    ok? =
      case args do
        ["rename", tid, _name] -> tid == ctx.id
        ["undo", "rename", tid, _hash] -> tid == ctx.id
        ["preview", "rename-undo", tid] -> tid == ctx.id
        _ -> false
      end

    if ok? do
      case Polianka.CLI.TopicOps.run(args, nil, actor) do
        {:print, text} -> %{"ok" => true, "print" => text}
        {:error, msg} -> %{"ok" => false, "error" => msg}
      end
    else
      %{"ok" => false, "error" => "topic_op: only rename ops of topic #{ctx.id}"}
    end
  end

  # records (lane D1, mode new): a TUI message is stored in this node's topic store (id = the client's id, so a resend
  # adds nothing) and answered at once; the node's message reconciler delivers it (TuiWorks, no hub on the path)
  # TuiNoHole by construction: the TUI shows the jcode session itself (the log), this node never serves it a copy
  defp record_op(cmd, ctx) do
    alias Polianka.Records.Message
    Polianka.Records.Monitors.watch(["TuiNoHole"])
    id = cmd["client_id"] || cmd["cmd_id"] || cmd["id"] || "cli:" <> Polianka.EventStore.new_id()
    data = cmd |> Message.data_of_command() |> Map.put("client_id", id)

    case Message.send(ctx.records, "lili", ctx.id, id, data) do
      {:ok, r} -> %{"ok" => true, "accepted" => true, "queued" => true, "id" => id, "status" => Message.status(r)}
      {:error, why} -> %{"ok" => false, "error" => "not stored: #{inspect(why, limit: 5)}"}
    end
  end

  defp op(ctx, op, extra) do
    Map.merge(%{"op" => op, "topic" => ctx.id, "actor" => "lili", "via" => "cli"}, extra)
  end

  defp pid_of(req) do
    case req["pid"] do
      nil -> nil
      p -> to_string(p)
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp restamp(holders) do
    t = now()
    Map.new(holders, fn {p, i} -> {p, if(i["kind"] == "tui", do: Map.put(i, "since", t), else: i)} end)
  end

  defp live_count(ctx) do
    ctx.runtime |> SessionTable.table_for() |> SessionTable.all() |> Enum.count(fn {_, r} -> r["status"] in @live end)
  end

  defp status(ctx, snap) do
    rows = SessionTable.all(SessionTable.table_for(ctx.runtime))

    %{
      "ok" => true,
      "topic" => ctx.id,
      "os_pid" => System.pid(),
      "release" => ctx.cfg[:release_sha],
      "mode" => to_string(ctx.cfg[:mode]),
      "sessions" => map_size(rows),
      "live" => live_count(ctx),
      "holders" => snap.holders,
      "closing" => snap.closing,
      "head_seq" => head_seq(ctx.id),
      "vm" => VmInfo.snapshot()
    }
  end

  defp head_seq(id) do
    case Reader.last_seq(Store.name(id), id) do
      n when is_integer(n) -> n
      _ -> nil
    end
  catch
    kind, reason ->
      Logger.debug("topic node #{id}: head_seq unavailable: #{inspect({kind, reason}, limit: 3)}")
      nil
  end

  # close: close the topic's sessions off the server, wait until none is live (bounded), then end the node.
  # stop: end the node at once.
  defp finish(st, false), do: st
  defp finish(st, :stop), do: end_node(%{st | closing: true})
  defp finish(%{closing: true} = st, :close), do: st

  defp finish(st, :close) do
    ctx = ctx(st)
    wait = st.cfg[:close_wait_ms] || 30_000
    stop = st.stop

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      Runtime.handle(ctx.runtime, op(ctx, "close_topic", %{"now" => true, "actor" => "cli"}))
      wait_closed(ctx, System.monotonic_time(:millisecond) + wait)
      log_exit(ctx.id, "close")
      stop.(0)
    end)

    %{st | closing: true}
  end

  defp pause(ms) do
    ref = make_ref()
    Process.send_after(self(), ref, ms)

    receive do
      ^ref -> :ok
    end
  end

  defp wait_closed(ctx, deadline) do
    if live_count(ctx) > 0 and System.monotonic_time(:millisecond) < deadline do
      pause(200)
      wait_closed(ctx, deadline)
    end
  end

  # the stop runs in a task, so the reply of the verb that asked is on the wire first
  defp end_node(st) do
    stop = st.stop
    id = st.id

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      pause(50)
      log_exit(id, "stop")
      stop.(0)
    end)

    st
  end

  defp log_exit(id, verb),
    do: Logger.info("edge cause: kind=node_exit topic=#{id} os_pid=#{System.pid()} detail=cli_#{verb}")

  # ------------------------------------------------------------ socket

  defp accept_loop(ls, owner) do
    case :gen_tcp.accept(ls) do
      {:ok, sock} ->
        {:ok, pid} = Task.Supervisor.start_child(Polianka.Tasks, fn -> serve(sock, owner) end)
        :gen_tcp.controlling_process(sock, pid)
        accept_loop(ls, owner)

      {:error, :closed} ->
        exit(:normal)

      {:error, _reason} ->
        accept_loop(ls, owner)
    end
  end

  defp serve(sock, owner) do
    reply =
      case read_line(sock) do
        {:ok, line} -> answer(line, owner)
        {:error, reason} -> %{"ok" => false, "error" => "read: #{inspect(reason)}"}
      end

    :gen_tcp.send(sock, JSON.encode!(reply) <> "\n")
    :gen_tcp.close(sock)
  end

  defp answer(line, owner) do
    case JSON.decode(line) do
      {:ok, req} when is_map(req) -> dispatch(owner, req)
      _ -> %{"ok" => false, "error" => "bad json"}
    end
  catch
    :exit, reason -> %{"ok" => false, "error" => "node busy: #{inspect(reason, limit: 3)}"}
  end

  defp listen(path) do
    :gen_tcp.listen(0, [
      :binary,
      ifaddr: {:local, path},
      active: false,
      packet: :raw,
      buffer: 262_144,
      backlog: 16
    ])
  end

  # the socket directory: this user's, with no group or other access
  defp ensure_dir(dir) do
    case File.stat(dir) do
      {:ok, %File.Stat{type: :directory, uid: uid, mode: mode}} ->
        cond do
          uid != File.stat!("/proc/self").uid -> {:error, {:dir_not_owned, dir, uid}}
          Bitwise.band(mode, 0o077) != 0 -> {:error, {:dir_mode, dir, Integer.to_string(Bitwise.band(mode, 0o777), 8)}}
          true -> :ok
        end

      {:ok, %File.Stat{type: type}} ->
        {:error, {:not_a_dir, dir, type}}

      {:error, reason} ->
        {:error, {:dir, dir, reason}}
    end
  end

  # an old socket nobody accepts on is removed; a live one is another node's
  defp clear_stale(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, _} ->
        case :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 1_000) do
          {:ok, s} ->
            :gen_tcp.close(s)
            {:error, :socket_in_use}

          {:error, _} ->
            File.rm(path)
            :ok
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # one request line of any length: raw chunks up to the newline. The line-mode driver
  # buffer cut long lines at 9216 bytes, which answered big sends with "bad json".
  defp read_line(sock), do: read_line(sock, [], 0, System.monotonic_time(:millisecond) + 120_000)

  defp read_line(sock, acc, size, deadline) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, chunk} -> take_line(sock, chunk, acc, size, deadline)
      {:error, :closed} when acc != [] -> {:ok, joined(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp take_line(sock, chunk, acc, size, deadline) do
    case :binary.match(chunk, "\n") do
      {at, _} ->
        {:ok, joined([binary_part(chunk, 0, at) | acc])}

      :nomatch ->
        cond do
          size + byte_size(chunk) > @max_request -> {:error, :too_large}
          System.monotonic_time(:millisecond) > deadline -> {:error, :timeout}
          true -> read_line(sock, [chunk | acc], size + byte_size(chunk), deadline)
        end
    end
  end

  defp joined(acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()
end
