defmodule Polianka.Records.Requests.Reload do
  @moduledoc """
  `reload` requests (home hub): one hub release run (`hot-reload-polianka-elixir`, `restart-polianka-elixir`,
  `deploy`) per request id, the `_hub_run` request id end to end. `Polianka.EdgeLink.HubRun` writes the request
  (writer and owner `hub`, `data`: `action`, `sha`, optional `manager`) and waits for its end; this reconciler,
  run by `Polianka.Records.Runners` on the hub as `#{inspect(__MODULE__)}.Runner`, owns every move after that:

    * `new` / `accepted`: start the run once (`World.start/3`, `HubRun.launch/3`: a request id whose verdict file
      exists is never started again, so a crash or a stale read between the start and the `running` write starts
      nothing twice) and move to `running`. A refused plan (unknown action, missing script, the name already
      running) ends `failed` with the refusal as its result.
    * `running`: follow the run's verdict file (`World.verdict/2`, `HubRun.verdict/2`, which settles a run whose
      child is gone): `done` / `failed` with the verdict map as `data["result"]`, kept `running` while the run
      lives or a restart handed it over (`restarting`), `failed` when the file is gone.
    * At the end the manager named in `data["manager"]` is woken (`Requests.wake_manager/3`).

  The run's task asks the runner for a pass when it ends, and the runner sweeps every few seconds, so a core that
  restarted under a run (a `restart` or `deploy`) settles it from the file at once.

  Writer side for other homes: a topic node whose link to the hub is down files its forwarded hub release
  (`Polianka.Actions.HubRelease`) here as well (recs.qnt `file` with REQ_RECORDS): `file_on_node/6` writes it in
  the node store, writer and owner `node:<topic>`, with a deadline. `Polianka.Records.Link` pushes it when the link
  is up, and the hub (`arrived/3`) runs it as `_hub_run` under the same id, or refuses it once it is past its
  deadline (`past_deadline/0`); the node then fails it and wakes its requester (`refused/4`). This reconciler never
  sees those: they are owned by the node.

  State (`Requests.runner_state/1` map): `:fx` (the effects module, default `World`) and `:hub_run` (opts for
  `HubRun`: `:checkout`, `:exec`, `:unit_active?`; tests).
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Reconciler, Record, Requests}
  require Logger

  @kind "reload"
  @past "link down past the reload deadline"

  def kind, do: @kind

  @doc "The registered name of the hub's reload runner."
  def runner, do: __MODULE__.Runner

  @impl true
  def fetch({_kind, id}, state), do: {:ok, fx(state).verdict(id, hub_opts(state))}

  @impl true
  def reconcile(%Record{} = r, {:ok, verdict}, state) do
    cond do
      r.state in ~w(new accepted) and verdict == nil -> start(r, state)
      # a read without a file may predate the start: only a fresh read decides the run is gone
      r.state == "running" and verdict == nil -> follow(r, fx(state).verdict(r.id, hub_opts(state)))
      r.state in ~w(new accepted running) -> follow(r, verdict)
      true -> :unchanged
    end
  end

  defp start(r, state) do
    case fx(state).start(r.id, r.data, hub_opts(state)) do
      {:ok, _} ->
        Logger.info("reload #{r.id}: #{r.data["action"]} started")
        {:advance, "running", "started"}

      {:error, msg} ->
        Logger.warning("reload #{r.id}: #{msg}")
        refusal = %{"state" => "done", "ok" => false, "refused" => true, "line" => msg, "req_id" => r.id}
        {:advance, "failed", msg, %{"result" => refusal}}
    end
  end

  defp follow(_r, %{"state" => "done"} = m) do
    if m["ok"] == true,
      do: {:advance, "done", m["line"] || "done", %{"result" => m}},
      else: {:advance, "failed", m["line"] || "failed", %{"result" => m}}
  end

  defp follow(r, %{"state" => s}) when s in ~w(running restarting) do
    if r.state == "running", do: :unchanged, else: {:advance, "running", "started"}
  end

  defp follow(_r, _verdict), do: {:error, "its verdict file is gone: the run cannot be followed"}

  @impl true
  def finish(item, result, ctx) do
    case Reconciler.write_result(item, result, ctx) do
      {:ok, %Record{} = r} = ok ->
        if Record.final?(r), do: woken(ctx, r)
        ok

      other ->
        other
    end
  end

  defp woken(ctx, r) do
    case Requests.wake_manager(ctx.store, ctx.writer, r) do
      {:error, why} -> Logger.warning("reload #{r.id}: #{r.state}, waking its manager failed: #{inspect(why)}")
      _ -> :ok
    end
  end

  defp fx(state), do: Requests.fx(state, __MODULE__.World)
  defp hub_opts(%{hub_run: o}) when is_list(o), do: o
  defp hub_opts(_state), do: []

  def submit(store, writer, owner, id, data, opts \\ []),
    do: Requests.submit(store, writer, @kind, id, Keyword.merge([owner: owner, parent: false, data: data], opts))

  @doc "The reason the hub gives for a node-filed reload that reached it after its deadline."
  def past_deadline, do: @past

  @doc """
  File a forwarded hub release `id` (`args`: `action`, `sha`) in the topic node's store, writer and owner
  `node:<topic>`, refused by the hub after `deadline_ms` (wall clock). `manager`, when given, is woken with the
  outcome of a refusal. Idempotent per id.
  """
  def file_on_node(store, topic, id, args, deadline_ms, manager \\ nil) do
    me = Requests.owner(topic)
    data = if is_binary(manager), do: Map.put(args, "manager", manager), else: args
    Requests.submit(store, me, @kind, id, topic: topic, owner: me, parent: false, deadline_ms: deadline_ms, data: data)
  end

  @doc "Whether `r` is a reload a node filed and nobody has run yet: the one `Polianka.Records.Link` pushes."
  def node_filed?(%Record{kind: @kind, half: "request", state: "new", writer: "node:" <> _ = w, owner: w}), do: true
  def node_filed?(_r), do: false

  @doc """
  Hub side: the node-filed reload `r` of `topic` arrived over the topic link. Past its deadline it is refused
  (`{:error, past_deadline()}`); otherwise `start.(topic, frame)` runs it as `_hub_run` with the request id (core
  runs a request id once), and `{:ok, :started}`.
  """
  def arrived(topic, %Record{} = r, start \\ nil) do
    cond do
      not node_filed?(r) ->
        {:error, :not_node_filed}

      is_integer(r.deadline_ms) and System.os_time(:millisecond) > r.deadline_ms ->
        Logger.warning("reload #{r.id} of #{topic}: #{@past}, refused")
        {:error, @past}

      true ->
        frame = %{"t" => "tool_req", "req_id" => r.id, "tool" => "_hub_run", "args" => Map.take(r.data, ~w(action sha))}
        Logger.info("reload #{r.id} of #{topic}: filed on the node while the link was down, starting it")
        (start || start_fun()).(topic, frame)
        {:ok, :started}
    end
  end

  defp start_fun do
    case Polianka.Config.get(:test_reload_start) do
      f when is_function(f, 2) ->
        f

      _ ->
        fn topic, frame ->
          Task.Supervisor.start_child(Polianka.Tasks, fn -> Polianka.EdgeLink.HubRun.topic_res(topic, frame) end)
        end
    end
  end

  @doc """
  Node side: the hub refused the node-filed reload `id` with `error` (a past deadline, or a bad record). The
  request is failed with the hub's reason and its manager woken, once.
  """
  def refused(store, topic, id, error) do
    me = Requests.owner(topic)
    reason = if error =~ @past, do: @past, else: "the hub refused the reload: " <> error

    with %Record{state: "new"} <- Requests.get(store, @kind, id),
         {:ok, %Record{} = r} <- Requests.result(store, me, {@kind, id}, "failed", nil, reason) do
      Requests.wake_manager(store, me, r)
    end
  end

  @doc "Node side: the hub's verdict `d` for the node-filed reload `id` ends it done or failed."
  def settle(store, topic, id, d) do
    state = if d["ok"] == true, do: "done", else: "failed"
    Requests.result(store, Requests.owner(topic), {@kind, id}, state, Map.take(d, ~w(ok exit line)), d["line"])
  end
end

defmodule Polianka.Records.Requests.Reload.World do
  @moduledoc "Real effects of a `reload` request: the hub run and its verdict file (`Polianka.EdgeLink.HubRun`)."

  alias Polianka.EdgeLink.HubRun

  @doc "Start the run of request `id` once: `{:ok, :started | :already}` or `{:error, refusal}`."
  def start(id, data, opts), do: HubRun.launch(id, data, opts)

  @doc "The run's verdict file (a gone child settled), or nil when it has none."
  def verdict(id, opts), do: HubRun.verdict(id, opts)
end
