defmodule Polianka.EdgeLink.HubRun do
  @moduledoc """
  Core's answer to `_hub_run`: a declared action that runs the hub's release (`hot-reload-polianka-elixir`,
  `restart-polianka-elixir`, `deploy`) from a topic node. A topic sandbox has no node name or cookie
  (rel/env.sh.eex, POLIANKA_ROLE=topic), so its scripts refuse there; core runs the same scripts with its
  own node name and cookie.

  Only these three names run, each with a fixed argv in the core checkout; the frame never carries a
  command. `deploy` takes its commit from `args.sha` (7 to 40 lowercase hex). Refused unless `:remote_edges`
  is literally `true` and the edge is paired and up. One run per name at a time (`Polianka.Registry` key
  `{:hub_run, name}`). Each script runs in its own systemd user scope, so `restart.sh` can restart the unit
  that started it and still run its health check and rollback.

  Opts (tests): `:exec` (default `Polianka.Actions.Runner.default_exec/2`), `:checkout` (default the core's
  working directory: the unit's WorkingDirectory is the checkout), `:edges` and `:core` (as TopicCreate).
  """

  alias Polianka.Tools

  # name => {script in the checkout, timeout ms}; deploy also takes the jcode checkout and the commit
  @runs %{
    "hot-reload-polianka-elixir" => {"scripts/hot-reload.sh", 900_000},
    "restart-polianka-elixir" => {"scripts/restart.sh", 300_000},
    "deploy" => {"scripts/deploy-jcode.sh", 600_000}
  }
  @sha ~r/\A[0-9a-f]{7,40}\z/
  @tail_bytes 4_000

  @doc "Send `{:edge_push, res(edge, frame, opts)}` to `reply_to` (the edge socket)."
  def push(reply_to, edge, frame, opts), do: send(reply_to, {:edge_push, res(edge, frame, opts)})

  @doc "The ToolResFrame for a `_hub_run` ToolReqFrame from `edge`."
  def res(edge, %{"req_id" => id} = frame, opts \\ []) do
    args = if is_map(frame["args"]), do: frame["args"], else: %{}

    with :ok <- allowed(edge, opts),
         {:ok, name, argv, checkout, timeout} <- plan(args, opts),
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

  defp run(id, name, argv, checkout, timeout, opts) do
    exec = opts[:exec] || (&Polianka.Actions.Runner.default_exec/2)
    # systemd-run puts the script in its own scope, outside the unit that started it
    scoped = ["systemd-run", "--user", "--scope", "--quiet", "--" | argv]
    r = exec.(scoped, %{cwd: checkout, timeout_ms: timeout, env: Polianka.Actions.Runner.runner_env(), on_output: nil})
    code = r[:code]
    ok = code == 0 and r[:timed_out] != true and is_nil(r[:error])

    details = %{
      "action" => name,
      "exit" => code,
      "timed_out" => r[:timed_out] == true,
      "error" => r[:error],
      "output" => tail(r[:stdout])
    }

    text = if ok, do: "#{name} ran (exit 0)", else: "#{name} failed (exit #{code || "none"})"
    Tools.to_res_frame(id, {:ok, %{"text" => text, "details" => details}})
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

  defp tail(s) when is_binary(s) and byte_size(s) > @tail_bytes,
    do: binary_part(s, byte_size(s) - @tail_bytes, @tail_bytes)

  defp tail(s) when is_binary(s), do: s
  defp tail(_), do: ""
end
