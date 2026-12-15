defmodule Polianka.EdgeLink.HubRun do
  @moduledoc """
  Core's answer to `_hub_run` and `_hub_run_status`: a declared action that runs the hub's release
  (`hot-reload-polianka-elixir`, `restart-polianka-elixir`, `deploy`) from a topic node. A topic sandbox has
  no node name or cookie (rel/env.sh.eex, POLIANKA_ROLE=topic), so its scripts refuse there; core runs the
  same scripts with its own node name and cookie.

  Only these five names run, each with a fixed argv in the core checkout; the frame never carries a
  command. `deploy` takes its commit from `args.sha` (7 to 40 lowercase hex); `relaunch-stale-sessions` takes
  `args.dry_run` (`true` or `false`, default `true`). `live-probe` takes `args.topic` and
  `args.session` (checked ids, read-only). Over an edge link (`res/3`) it is
  refused unless `:remote_edges` is literally `true` and the edge is paired and up; a topic node asks over its
  topic link instead (`topic_res/3`), which admitted it as the topic's home already. One run per name at a
  time (`Polianka.Registry` key `{:hub_run, name}`). Each script runs in its own systemd user scope, so
  `restart.sh` can restart the unit that started it and still run its health check and rollback.

  The verdict is durable: `<checkout>/var/hub-run/<req_id>.json` holds `running`, then `done` with ok, exit,
  output tail and line. The script gets that path as POLIANKA_ACTION_RESULT, so a restart.sh or hot-reload.sh
  that restarts core writes its own verdict there. A topic that lost the reply, or restarted, asks
  `_hub_run_status` with the request id. A repeated `_hub_run` for an id that has a file runs nothing: it
  answers from the file. A file still `running` whose run is gone (this core no longer runs it, and the
  scope unit a previous core started is not active) is settled as failed, `child gone`, before answering
  (`live_or_gone/3`), so a core restart never leaves a topic waiting on a run that cannot finish.

  Records (an asking topic, or the edge's `_cmd:<edge>` topic, with a records store): the run is a `reload`
  request in the hub store (`Polianka.Topic.store/0`), id the request id, written by and owned by `hub`, before
  anything runs (c10 rule 7). The reload reconciler (`Polianka.Records.Requests.Reload`, hub runner) starts it once
  (`launch/3`), follows the file (`verdict/2`) and ends it `done` or `failed` with the verdict map as its result
  (a refused plan ends it `failed`); this module only writes the request and waits for its end. A repeated
  `_hub_run` or a `_hub_run_status` for a final request answers from the record, also when the file is gone; a
  status of an open one answers from the file and asks the runner for a pass. The file stays the executor's
  verdict (the scripts write it). If the request cannot be written, or the hub's reload runner is not up, the run
  takes the old path (in the asking process, file only) and says so in the log.

  Opts (tests): `:exec` (default `Polianka.Actions.Runner.default_exec/2`), `:checkout` (default the core's
  working directory: the unit's WorkingDirectory is the checkout), `:edges` and `:core` (as TopicCreate),
  `:records_store` (default `Polianka.Topic.store/0`), `:submit` (default `Polianka.Records.Requests.submit/5`),
  `:runner` (the reload runner, default `Polianka.Records.Requests.Reload.runner/0`).
  """

  alias Polianka.Actions.{Liveness, Runner}
  alias Polianka.Records.{Record, Requests}
  alias Polianka.Records.Requests.Reload
  alias Polianka.Tools
  require Logger

  # name => {script in the checkout, timeout ms}; deploy also takes the jcode checkout and the commit
  @runs %{
    "hot-reload-polianka-elixir" => {"scripts/hot-reload.sh", 900_000},
    "restart-polianka-elixir" => {"scripts/restart.sh", 300_000},
    "deploy" => {"scripts/deploy-jcode.sh", 1_800_000},
    "relaunch-stale-sessions" => {"scripts/relaunch-stale.sh", 240_000},
    "live-probe" => {"scripts/live-probe.sh", 120_000}
  }
  @sha ~r/\A[0-9a-f]{7,40}\z/
  @topic_id ~r/\A[A-Za-z0-9_.-]{1,80}\z/
  @session_id ~r/\As_[A-Za-z0-9]{1,80}\z/
  @req ~r/\Ahub-run-[A-Za-z0-9_-]{1,80}\z/
  @tail_bytes 4_000
  # a waiting start looks at the record and the file this often; a launch waits this long for its task
  @follow_ms 2_000
  @launch_ms 10_000

  @doc "Send `{:edge_push, res(edge, frame, opts)}` to `reply_to` (the edge socket)."
  def push(reply_to, edge, frame, opts), do: send(reply_to, {:edge_push, res(edge, frame, opts)})

  @doc "The ToolResFrame for a `_hub_run` or `_hub_run_status` ToolReqFrame from `edge`."
  def res(edge, %{"req_id" => id} = frame, opts \\ []) do
    Logger.info("hub run #{id}: #{frame["tool"]} received from #{inspect(edge)}")

    case allowed(edge, opts) do
      :ok ->
        opts = Keyword.put(opts, :rec_topic, Polianka.EdgeLink.CmdLog.topic(edge))
        if frame["tool"] == "_hub_run_status", do: status(id, frame, opts), else: start(id, frame, opts)

      {:error, msg} ->
        Tools.to_res_frame(id, {:error, msg})
    end
  end

  @doc """
  The ToolResFrame for a `_hub_run` or `_hub_run_status` ToolReqFrame that the topic node of `topic` asked over
  its topic link (`hub_run` / `hub_run_status` ask, `Polianka.TopicLink.Hub`). The topic link already admitted
  that node as the topic's home, so no paired edge is needed: topic nodes have no edge link to core.
  """
  def topic_res(topic, frame, opts \\ [])

  def topic_res(topic, %{"req_id" => id} = frame, opts) when is_binary(topic) and topic != "" and is_binary(id) do
    Logger.info("hub run #{id}: #{frame["tool"]} received from the topic link of #{topic}")
    opts = Keyword.put(opts, :rec_topic, topic)
    if frame["tool"] == "_hub_run_status", do: status(id, frame, opts), else: start(id, frame, opts)
  end

  def topic_res(topic, frame, _opts) do
    id = if is_map(frame) and is_binary(frame["req_id"]), do: frame["req_id"], else: "hub-run-unknown"
    Logger.warning("hub run #{id}: refused a bad request from the topic link of #{inspect(topic)}")
    Tools.to_res_frame(id, {:error, "_hub_run refused: bad request"})
  end

  defp start(id, frame, opts) do
    if valid_id?(id) do
      case rec_submit(id, frame, opts) do
        {_store, %Record{} = r} when r.state in ~w(done failed cancelled) -> rec_answer(id, r)
        {store, %Record{}} -> follow(id, store, opts)
        nil -> inline(id, frame, opts)
      end
    else
      Tools.to_res_frame(id, {:error, "_hub_run refused: bad request id"})
    end
  end

  # no record (records off, or its write failed): the run goes on in this process, its file is the only verdict
  defp inline(id, frame, opts) do
    case read(path(opts, id)) do
      nil -> fresh(id, frame, opts)
      m -> answer(id, live_or_gone(path(opts, id), m, opts))
    end
  end

  defp fresh(id, frame, opts) do
    with {:ok, name, argv, checkout, timeout} <- plan(args(frame), opts),
         :ok <- register(name, id) do
      try do
        write(path(opts, id), running_rec(id, name, System.os_time(:millisecond)))
        final = run(id, name, argv, checkout, timeout, opts)
        Tools.to_res_frame(id, {:ok, %{"text" => final["line"], "details" => final}})
      after
        Registry.unregister(Polianka.Registry, {:hub_run, name})
      end
    else
      {:error, msg} -> Tools.to_res_frame(id, {:error, msg})
    end
  end

  defp status(id, frame, opts) do
    key = args(frame)["req_id"]
    rec = valid_id?(key) && rec_lookup(key, opts)

    case {rec, valid_id?(key) && read(path(opts, key))} do
      {{_, %Record{} = r}, _} when r.state in ~w(done failed cancelled) ->
        rec_answer(id, r)

      {rec, %{} = m} ->
        # the reload reconciler moves the request; the status only asks it for a pass
        if rec, do: poke(key, opts)
        answer(id, live_or_gone(path(opts, key), m, opts))

      _ ->
        Tools.to_res_frame(id, {:error, "_hub_run_status: no record of #{inspect(key)} on this core"})
    end
  end

  # -- records (switch `reload` new): the run as a `reload` request owned by `hub` ---------------------------

  @rec_writer "hub"

  # {store, record} when the switch is new and the request is written (or was already), else nil (old path)
  defp rec_submit(id, frame, opts) do
    with {store, topic} <- rec_on(opts) do
      submit = opts[:submit] || (&Requests.submit/5)
      data = Map.take(args(frame), ["action", "sha", "manager", "dry_run", "topic", "session"])
      fields = [topic: topic, owner: @rec_writer, parent: false, data: data]

      case Polianka.Safe.run(
             :hub_run_record,
             fn -> submit.(store, @rec_writer, "reload", id, fields) end,
             {:error, :raised}
           ) do
        {:ok, %Record{} = r} ->
          Logger.info("hub run #{id}: reload request recorded (#{r.state}) for #{topic}")
          {store, r}

        other ->
          Logger.warning("hub run #{id}: reload request not recorded (#{inspect(other)}), running the old path")
          nil
      end
    end
  end

  defp rec_lookup(id, opts) do
    with {store, _topic} <- rec_on(opts),
         %Record{} = r <- Polianka.Safe.run(:hub_run_record, fn -> Requests.get(store, "reload", id) end, nil) do
      {store, r}
    else
      _ -> nil
    end
  end

  defp rec_on(opts) do
    store = Keyword.get_lazy(opts, :records_store, &Polianka.Topic.store/0)
    topic = opts[:rec_topic]

    if is_binary(topic) and store != nil, do: {store, topic}, else: nil
  end

  defp rec_answer(id, %Record{} = r) do
    m = if is_map(r.data["result"]), do: r.data["result"], else: %{"state" => "done", "ok" => false, "line" => r.reason}

    if m["refused"] == true,
      do: Tools.to_res_frame(id, {:error, m["line"] || r.reason || "_hub_run refused"}),
      else: answer(id, Map.put(m, "state", "done"))
  end

  # The request is written: the reload reconciler (`Polianka.Records.Requests.Reload`) starts it once and ends it;
  # this waits for the end, or for a restart to hand the run over (`restarting`: the answer is lost with this
  # core anyway, and the topic asks `_hub_run_status`), or for the action's timeout, and answers what is known.
  # A core whose reload runner is not up yet (hot loaded before a restart) runs it here; the runner settles the
  # request from the file once it is up.
  defp follow(id, store, opts) do
    if runner_for?(store, opts) do
      poke(id, opts)
      deadline = System.monotonic_time(:millisecond) + wait_ms(id, store) + 60_000
      wait(id, store, opts, deadline)
    else
      Logger.warning("hub run #{id}: the reload runner is not up, running it here")
      inline(id, %{"args" => Requests.get(store, "reload", id).data}, opts)
    end
  end

  defp wait(id, store, opts, deadline) do
    left = deadline - System.monotonic_time(:millisecond)
    r = Polianka.Safe.run(:hub_run_record, fn -> Requests.wait(store, "reload", id, min(left, @follow_ms)) end, nil)
    file = read(path(opts, id))

    cond do
      match?(%Record{}, r) and Record.final?(r) -> rec_answer(id, r)
      match?(%{"state" => "restarting"}, file) -> answer(id, file)
      left > @follow_ms -> wait(id, store, opts, deadline)
      is_map(file) -> answer(id, file)
      true -> answer(id, %{"state" => "running", "req_id" => id, "line" => "hub run #{id} not started yet"})
    end
  end

  defp wait_ms(id, store) do
    action = with %Record{data: %{"action" => a}} <- Requests.get(store, "reload", id), do: a
    {_, timeout} = Map.get(@runs, action, {nil, 1_800_000})
    timeout
  end

  defp runner_pid(opts), do: GenServer.whereis(opts[:runner] || Reload.runner())

  # the hub's reload runner reconciles `Polianka.EventStore` (core/supervisor.ex); a request in another store
  # (tests) is followed only by the runner named in opts
  defp runner_for?(store, opts),
    do: runner_pid(opts) != nil and (opts[:runner] != nil or store == Polianka.EventStore)

  defp poke(id, opts) do
    case runner_pid(opts) do
      nil -> :ok
      pid -> send(pid, {:enqueue, {"reload", id}})
    end
  end

  @doc """
  The reload reconciler's start (`Polianka.Records.Requests.Reload.World`): run request `id` (`data`: `action`,
  `sha`) once. A request id with a verdict file is never started again: `{:ok, :already}`. Otherwise the plan is
  checked and a task under `Polianka.Tasks` takes the action's name (one run per name), writes the running file,
  answers `{:ok, :started}`, runs the script, settles the file and asks the reload runner for a pass. A refused plan
  or a taken name is `{:error, msg}`. Opts as `res/3` plus `:runner`.
  """
  def launch(id, data, opts) do
    file = path(opts, id)

    with true <- valid_id?(id) || {:error, "_hub_run refused: bad request id"},
         nil <- read(file),
         {:ok, name, argv, checkout, timeout} <- plan(data, opts) do
      spawn_run(id, name, argv, checkout, timeout, opts)
    else
      %{} -> {:ok, :already}
      {:error, msg} -> {:error, msg}
    end
  end

  defp spawn_run(id, name, argv, checkout, timeout, opts) do
    parent = self()
    ref = make_ref()

    {:ok, pid} =
      Task.Supervisor.start_child(Polianka.Tasks, fn ->
        case register(name, id) do
          :ok ->
            write(path(opts, id), running_rec(id, name, System.os_time(:millisecond)))
            send(parent, {ref, {:ok, :started}})
            final = run(id, name, argv, checkout, timeout, opts)
            Logger.info("hub run #{id}: #{name} ended (#{final["line"]})")
            poke(id, opts)

          e ->
            send(parent, {ref, e})
        end
      end)

    mon = Process.monitor(pid)

    receive do
      {^ref, res} ->
        Process.demonitor(mon, [:flush])
        res

      {:DOWN, ^mon, _, _, why} ->
        # it died before it took the name: nothing ran, the next pass starts it (or finds its file)
        exit({:hub_run_launch_died, why})
    after
      @launch_ms ->
        # busy, not failed: the next pass finds its file or starts it
        exit(:hub_run_launch_timeout)
    end
  end

  @doc "The verdict file of request `id` (a running one whose child is gone settled, `live_or_gone/3`), or nil."
  def verdict(id, opts) do
    file = path(opts, id)

    case valid_id?(id) && read(file) do
      %{} = m -> live_or_gone(file, m, opts)
      _ -> nil
    end
  end

  # the verdict so far: state done, or running / restarting with the file's fields
  defp answer(id, m) do
    Tools.to_res_frame(id, {:ok, %{"text" => m["line"] || "#{m["action"]} #{m["state"]}", "details" => m}})
  end

  @doc """
  A `running` record whose run is gone is settled here, once: `done`, ok false, `gone` true, `why`, line
  `"<action> failed: child gone (<why>)"`. A run is alive while this core has it registered (`{:hub_run, name}`
  with its request id) or, for a record a previous core wrote, while its systemd scope unit is active (opts
  `:unit_active?` in tests). A record without an owner, or one whose unit cannot be checked past the action's
  timeout, is gone. Any other record is returned as it is.
  """
  def live_or_gone(file, %{"state" => "running"} = m, opts) do
    case liveness(m, opts) do
      :alive ->
        m

      {:gone, cause} ->
        Logger.warning("hub run #{m["req_id"]}: #{m["action"]} is recorded running but its child is gone: #{cause}")
        now = System.os_time(:millisecond)

        write(
          file,
          Map.merge(m, %{
            "state" => "done",
            "ok" => false,
            "gone" => true,
            "why" => cause,
            "line" => "#{m["action"]} failed: child gone (#{cause})",
            "ms" => now - (m["started_ms"] || now)
          })
        )
    end
  end

  def live_or_gone(_file, m, _opts), do: m

  defp liveness(m, opts) do
    me = System.pid()

    cond do
      registered?(m["action"], m["req_id"]) ->
        :alive

      m["core_pid"] == me ->
        {:gone, "its run on this core (os pid #{me}) ended without a verdict"}

      not is_binary(m["unit"]) ->
        {:gone, "core restarted under it, and its record names no owner to check"}

      is_binary(m["boot_id"]) and m["boot_id"] != Liveness.boot_id() ->
        {:gone, "the machine rebooted under it"}

      true ->
        unit_liveness(m, opts)
    end
  end

  defp unit_liveness(m, opts) do
    case (opts[:unit_active?] || (&unit_active?/1)).(m["unit"]) do
      true ->
        :alive

      false ->
        {:gone, "core #{m["core_pid"] || "?"} restarted under it and its scope #{m["unit"]} is not active"}

      :unknown ->
        {_, timeout} = Map.get(@runs, m["action"], {nil, 1_800_000})

        if System.os_time(:millisecond) - (m["started_ms"] || 0) > timeout,
          do: {:gone, "no verdict within its #{div(timeout, 60_000)} min timeout and its scope cannot be checked"},
          else: :alive
    end
  end

  # true / false from `systemctl --user is-active`, :unknown when systemctl cannot answer
  defp unit_active?(unit) do
    case System.cmd("systemctl", ["--user", "is-active", unit], stderr_to_stdout: true, env: []) do
      {_, 0} -> true
      {out, _} -> if out =~ ~r/inactive|failed|unknown|not.found|could not be found/, do: false, else: :unknown
    end
  rescue
    e in ErlangError ->
      Logger.warning("hub_run: systemctl is-active #{unit} failed: #{Exception.message(e)}")
      :unknown
  end

  defp registered?(name, id) do
    is_binary(name) and
      Enum.any?(Registry.lookup(Polianka.Registry, {:hub_run, name}), fn {_, v} -> v == id end)
  end

  @doc "The systemd scope unit a hub run with request id `id` runs in."
  def unit(id), do: "polianka-#{id}.scope"

  # runs the script of a running file and settles the file: the final verdict map
  defp run(id, name, argv, checkout, timeout, opts) do
    exec = opts[:exec] || (&Runner.default_exec/2)
    file = path(opts, id)
    t0 = (read(file) || %{})["started_ms"] || System.os_time(:millisecond)

    # systemd-run puts the script in its own named scope, outside the unit that started it
    scoped = ["systemd-run", "--user", "--scope", "--quiet", "--unit=" <> unit(id), "--" | argv]
    env = Runner.runner_env() |> Enum.to_list() |> Kernel.++([{"POLIANKA_ACTION_RESULT", file}])
    r = exec.(scoped, %{cwd: checkout, timeout_ms: timeout, env: env, on_output: nil})
    code = r[:code]
    ok = code == 0 and r[:timed_out] != true and is_nil(r[:error])
    text = if ok, do: "#{name} ran (exit 0)", else: "#{name} failed (exit #{code || "none"})"
    final = settle(file, done_rec(id, name, r, ok, text, t0))
    Map.put_new(final, "line", text)
  end

  defp running_rec(id, name, t0) do
    %{
      "state" => "running",
      "action" => name,
      "req_id" => id,
      "started_ms" => t0,
      # who owns the run: a core that restarts finds out whether it is still there (`live_or_gone/3`)
      "core_pid" => System.pid(),
      "boot_id" => Liveness.boot_id(),
      "unit" => unit(id)
    }
  end

  defp done_rec(id, name, r, ok, text, t0) do
    %{
      "state" => "done",
      "action" => name,
      "req_id" => id,
      "ok" => ok,
      "exit" => r[:code],
      "timed_out" => r[:timed_out] == true,
      "error" => r[:error],
      "output" => tail(r[:stdout]),
      "line" => text,
      "ms" => System.os_time(:millisecond) - t0
    }
  end

  # the script's own verdict keeps its ok and its line (restart.sh says what a rollback did); one that handed a
  # restart over (restarting) is left as it is: its finisher writes the verdict
  defp settle(file, done) do
    case read(file) do
      %{"state" => "restarting"} = m ->
        m

      %{"state" => "done"} = m ->
        write(file, Map.merge(done, %{"ok" => m["ok"] == true, "line" => m["line"] || done["line"]}))

      _ ->
        write(file, done)
    end
  end

  defp plan(args, opts) do
    name = args["action"]

    case Map.fetch(@runs, name) do
      :error ->
        {:error, "_hub_run refused: #{inspect(name)} is not a hub release action"}

      {:ok, {rel, timeout}} ->
        checkout = opts[:checkout] || File.cwd!()
        script = Path.join(checkout, rel)

        cond do
          not File.regular?(script) ->
            {:error, "_hub_run refused: #{rel} is missing in #{checkout}"}

          name == "deploy" and not (is_binary(args["sha"]) and Regex.match?(@sha, args["sha"])) ->
            {:error, "_hub_run refused: deploy needs a commit sha (7 to 40 lowercase hex)"}

          name == "deploy" ->
            {:ok, name, ["bash", script, Path.join(checkout, "jcode"), args["sha"]], checkout, timeout}

          name == "relaunch-stale-sessions" ->
            relaunch(name, script, checkout, timeout, args["dry_run"])

          name == "live-probe" ->
            probe(name, script, checkout, timeout, args["topic"], args["session"])

          true ->
            {:ok, name, ["bash", script], checkout, timeout}
        end
    end
  end

  defp relaunch(name, script, checkout, timeout, dry) do
    case dry_run(dry) do
      {:ok, flag} -> {:ok, name, ["bash", script, flag], checkout, timeout}
      :error -> {:error, "_hub_run refused: dry_run must be true or false"}
    end
  end

  # a read-only probe of one topic and one session: both ids are checked before they reach the script's argv
  defp probe(name, script, checkout, timeout, topic, session) do
    valid =
      is_binary(topic) and is_binary(session) and Regex.match?(@topic_id, topic) and
        Regex.match?(@session_id, session)

    if valid do
      {:ok, name, ["bash", script, topic, session], checkout, timeout}
    else
      {:error, "_hub_run refused: live-probe needs a topic id and a session id (s_ then letters and digits)"}
    end
  end

  # the relaunch script's argument; a missing value is the dry run, so a request that forgets it changes nothing
  defp dry_run(nil), do: {:ok, "true"}
  defp dry_run(v) when v in [true, "true"], do: {:ok, "true"}
  defp dry_run(v) when v in [false, "false"], do: {:ok, "false"}
  defp dry_run(_), do: :error

  defp register(name, id) do
    case Registry.register(Polianka.Registry, {:hub_run, name}, id) do
      {:ok, _} -> :ok
      {:error, {:already_registered, _}} -> {:error, "_hub_run refused: #{name} is already running on this core"}
    end
  end

  defp allowed(edge, opts) do
    cond do
      not remote_edges?() ->
        {:error, "_hub_run refused: this core does not accept remote edges"}

      not is_binary(edge) or edge == "" ->
        {:error, "_hub_run refused: unauthenticated link"}

      not up?(edge, opts) ->
        {:error, "_hub_run refused: edge #{inspect(edge)} is not paired and up"}

      true ->
        :ok
    end
  end

  # literally `remote_edges: true` (POLIANKA_REMOTE_EDGES=1), as TopicCreate
  defp remote_edges?, do: Polianka.Config.get(:remote_edges) == true

  defp up?(edge, opts) do
    edges =
      Keyword.get_lazy(opts, :edges, fn -> Polianka.EdgeLink.Core.edges(opts[:core] || Polianka.EdgeLink.Core) end)

    match?(%{up: true}, is_map(edges) && edges[edge])
  catch
    :exit, _ -> false
  end

  defp path(opts, id), do: Path.join([opts[:checkout] || File.cwd!(), "var", "hub-run", id <> ".json"])

  defp valid_id?(id), do: is_binary(id) and Regex.match?(@req, id)

  defp args(frame), do: if(is_map(frame["args"]), do: frame["args"], else: %{})

  defp write(file, map) do
    :ok = Polianka.Persist.Raw.write_atomic(:export, file, JSON.encode!(map))
    map
  end

  defp read(file) do
    case File.read(file) do
      {:ok, bin} ->
        case JSON.decode(bin) do
          {:ok, %{} = m} -> m
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp tail(s) when is_binary(s) and byte_size(s) > @tail_bytes,
    do: binary_part(s, byte_size(s) - @tail_bytes, @tail_bytes)

  defp tail(s) when is_binary(s), do: s
  defp tail(_), do: ""
end
