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
  answers from the file.

  Opts (tests): `:exec` (default `Polianka.Actions.Runner.default_exec/2`), `:checkout` (default the core's
  working directory: the unit's WorkingDirectory is the checkout), `:edges` and `:core` (as TopicCreate).
  """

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
        m -> answer(id, m)
      end
    else
      Tools.to_res_frame(id, {:error, "_hub_run refused: bad request id"})
    end
  end

  defp fresh(id, frame, opts) do
    with {:ok, name, argv, checkout, timeout} <- plan(args(frame), opts),
         :ok <- register(name) do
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
      %{} = m -> answer(id, m)
      _ -> Tools.to_res_frame(id, {:error, "_hub_run_status: no record of #{inspect(key)} on this core"})
    end
  end

  # the verdict so far: state done, or running / restarting with the file's fields
  defp answer(id, m) do
    Tools.to_res_frame(id, {:ok, %{"text" => m["line"] || "#{m["action"]} #{m["state"]}", "details" => m}})
  end

  defp run(id, name, argv, checkout, timeout, opts) do
    exec = opts[:exec] || (&Polianka.Actions.Runner.default_exec/2)
    file = path(opts, id)
    t0 = System.os_time(:millisecond)
    write(file, %{"state" => "running", "action" => name, "req_id" => id, "started_ms" => t0})

    # systemd-run puts the script in its own scope, outside the unit that started it
    scoped = ["systemd-run", "--user", "--scope", "--quiet", "--" | argv]
    env = Polianka.Actions.Runner.runner_env() |> Enum.to_list() |> Kernel.++([{"POLIANKA_ACTION_RESULT", file}])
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

  defp register(name) do
    case Registry.register(Polianka.Registry, {:hub_run, name}, nil) do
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
