defmodule Polianka.EdgeLink.HubRun do
  @moduledoc """
  Core's answer to `_hub_run` and `_hub_run_status`: a declared action that runs the hub's release
  (`hot-reload-polianka-elixir`, `restart-polianka-elixir`, `deploy`) from a topic node. A topic sandbox has
  no node name or cookie (rel/env.sh.eex, POLIANKA_ROLE=topic), so its scripts refuse there; core runs the
  same scripts with its own node name and cookie.

  Only these three names run, each with a fixed argv in the core checkout; the frame never carries a
  command. `deploy` takes its commit from `args.sha` (7 to 40 lowercase hex). Over an edge link (`res/3`) it is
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

  Opts (tests): `:exec` (default `Polianka.Actions.Runner.default_exec/2`), `:checkout` (default the core's
  working directory: the unit's WorkingDirectory is the checkout), `:edges` and `:core` (as TopicCreate).
  """

  alias Polianka.Actions.{Liveness, Runner}
  alias Polianka.Tools
  require Logger

  # name => {script in the checkout, timeout ms}; deploy also takes the jcode checkout and the commit
  @runs %{
    "hot-reload-polianka-elixir" => {"scripts/hot-reload.sh", 900_000},
    "restart-polianka-elixir" => {"scripts/restart.sh", 300_000},
    "deploy" => {"scripts/deploy-jcode.sh", 1_800_000}
  }
  @sha ~r/\A[0-9a-f]{7,40}\z/
  @req ~r/\Ahub-run-[A-Za-z0-9_-]{1,80}\z/
  @tail_bytes 4_000

  @doc "Send `{:edge_push, res(edge, frame, opts)}` to `reply_to` (the edge socket)."
  def push(reply_to, edge, frame, opts), do: send(reply_to, {:edge_push, res(edge, frame, opts)})

  @doc "The ToolResFrame for a `_hub_run` or `_hub_run_status` ToolReqFrame from `edge`."
  def res(edge, %{"req_id" => id} = frame, opts \\ []) do
    Logger.info("hub run #{id}: #{frame["tool"]} received from #{inspect(edge)}")

    case allowed(edge, opts) do
      :ok ->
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
    if frame["tool"] == "_hub_run_status", do: status(id, frame, opts), else: start(id, frame, opts)
  end

  def topic_res(topic, frame, _opts) do
    id = if is_map(frame) and is_binary(frame["req_id"]), do: frame["req_id"], else: "hub-run-unknown"
    Logger.warning("hub run #{id}: refused a bad request from the topic link of #{inspect(topic)}")
    Tools.to_res_frame(id, {:error, "_hub_run refused: bad request"})
  end

  defp start(id, frame, opts) do
    if valid_id?(id) do
      case read(path(opts, id)) do
        nil -> fresh(id, frame, opts)
        m -> answer(id, live_or_gone(path(opts, id), m, opts))
      end
    else
      Tools.to_res_frame(id, {:error, "_hub_run refused: bad request id"})
    end
  end

  defp fresh(id, frame, opts) do
    with {:ok, name, argv, checkout, timeout} <- plan(args(frame), opts),
         :ok <- register(name, id) do
      try do
        run(id, name, argv, checkout, timeout, opts)
      after
        Registry.unregister(Polianka.Registry, {:hub_run, name})
      end
    else
      {:error, msg} -> Tools.to_res_frame(id, {:error, msg})
    end
  end

  defp status(id, frame, opts) do
    key = args(frame)["req_id"]

    case valid_id?(key) && read(path(opts, key)) do
      %{} = m -> answer(id, live_or_gone(path(opts, key), m, opts))
      _ -> Tools.to_res_frame(id, {:error, "_hub_run_status: no record of #{inspect(key)} on this core"})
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

  defp run(id, name, argv, checkout, timeout, opts) do
    exec = opts[:exec] || (&Runner.default_exec/2)
    file = path(opts, id)
    t0 = System.os_time(:millisecond)

    write(file, %{
      "state" => "running",
      "action" => name,
      "req_id" => id,
      "started_ms" => t0,
      # who owns the run: a core that restarts finds out whether it is still there (`live_or_gone/3`)
      "core_pid" => System.pid(),
      "boot_id" => Liveness.boot_id(),
      "unit" => unit(id)
    })

    # systemd-run puts the script in its own named scope, outside the unit that started it
    scoped = ["systemd-run", "--user", "--scope", "--quiet", "--unit=" <> unit(id), "--" | argv]
    env = Runner.runner_env() |> Enum.to_list() |> Kernel.++([{"POLIANKA_ACTION_RESULT", file}])
    r = exec.(scoped, %{cwd: checkout, timeout_ms: timeout, env: env, on_output: nil})
    code = r[:code]
    ok = code == 0 and r[:timed_out] != true and is_nil(r[:error])
    text = if ok, do: "#{name} ran (exit 0)", else: "#{name} failed (exit #{code || "none"})"

    done = %{
      "state" => "done",
      "action" => name,
      "req_id" => id,
      "ok" => ok,
      "exit" => code,
      "timed_out" => r[:timed_out] == true,
      "error" => r[:error],
      "output" => tail(r[:stdout]),
      "line" => text,
      "ms" => System.os_time(:millisecond) - t0
    }

    final = settle(file, done)
    Tools.to_res_frame(id, {:ok, %{"text" => final["line"] || text, "details" => final}})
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

          true ->
            {:ok, name, ["bash", script], checkout, timeout}
        end
    end
  end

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
