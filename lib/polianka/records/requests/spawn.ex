defmodule Polianka.Records.Requests.Spawn do
  @moduledoc """
  Owner reconciler for `spawn` requests (issue 4: nothing refused while the target boots). The id is the session
  id, so asking to spawn a session that is already asked for is the same request. The owner (`node:<topic>`)
  checks the world first: a live session ends `done` "already live"; a topic whose runtime is not attached keeps the
  request `accepted` "topic_not_running" (no paused ghost row) and the next pass after attach starts it.

  Effects (`state.fx`, default `World`): `live?/1`, `attached?/1`, `start/1`.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Record, Requests}

  @kind "spawn"

  def kind, do: @kind

  def submit(store, writer, topic, sid, data \\ %{}, opts \\ []) do
    data = Map.merge(%{"session" => sid, "topic" => topic}, Map.new(data, fn {k, v} -> {to_string(k), v} end))
    Requests.submit(store, writer, @kind, sid, Keyword.merge([topic: topic, data: data], opts))
  end

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  def reconcile(%Record{data: d} = r, _actual, state) do
    fx = Requests.fx(state, __MODULE__.World)

    cond do
      not Requests.acting?(state, @kind, r.topic) ->
        :unchanged

      fx.live?(d) ->
        {:advance, "done", "already live", %{"result" => %{"started" => false}}}

      not fx.attached?(d) ->
        if r.state == "accepted", do: :unchanged, else: {:advance, "accepted", "topic_not_running"}

      true ->
        case fx.start(d) do
          {:ok, res} -> {:advance, "done", "started", %{"result" => res}}
          {:error, why} -> {:error, "start failed: " <> to_string(why)}
        end
    end
  end
end

defmodule Polianka.Records.Requests.Spawn.World do
  @moduledoc """
  Real effects of a spawn. Reads: the runtime's session row (`Runtime.session_row/2`, live when `starting|live`)
  and the topic's start gate (`Polianka.Topic.Owner.start_allowed?/1`). The start is the old `spawn` edge
  command, applied once (marked with the request's `effect_key`), through lane A's
  `Polianka.Machine.Daemon.start_session/2` (lease and busy guards) when that module is present.
  """

  alias Polianka.Records.Requests.Edge

  @live ~w(starting live)

  def live?(d), do: Edge.status(d["session"]) in @live
  def attached?(d), do: Edge.start_allowed?(d["topic"])

  def start(d) do
    # a request written by `Requests.Gate` carries the whole old command (name, spawn, cwd, slug, ...)
    base =
      if is_map(d["cmd"]), do: d["cmd"], else: Map.take(d, ~w(topic model thinking effort prompt parent role explicit))

    cmd = Map.merge(base, %{"op" => "spawn", "session" => d["session"], "records_request" => d["effect_key"]})

    Edge.start(d["session"], fn -> Edge.apply_cmd(cmd) end, fn -> attached?(d) end)
  end
end

defmodule Polianka.Records.Requests.Handoff do
  @moduledoc """
  Owner reconciler for `handoff` requests. The id is `"<sid>:handoff"`; `data`: `when` (now|after_task|never),
  `note`, `session`. `never` ends `done` at once; `after_task` waits (`accepted`) while the session is busy; the
  handoff itself (`fx.handoff/1`, the old `Handoff.decide` path) runs once, its result on the record.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Record, Requests}

  @kind "handoff"

  def kind, do: @kind
  def id(sid), do: sid <> ":handoff"

  @doc "Opt `id:` (default `id/1`): one request per handoff command (`Requests.Gate`)."
  def submit(store, writer, topic, sid, data, opts \\ []) do
    {id, opts} = Keyword.pop(opts, :id, id(sid))
    data = Map.new(data, fn {k, v} -> {to_string(k), v} end)
    data = Map.merge(%{"session" => sid, "topic" => topic, "when" => "now"}, data)
    Requests.submit(store, writer, @kind, id, Keyword.merge([topic: topic, data: data], opts))
  end

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  def reconcile(%Record{data: d} = r, _actual, state) do
    fx = Requests.fx(state, __MODULE__.World)

    cond do
      not Requests.acting?(state, @kind, r.topic) ->
        :unchanged

      d["when"] == "never" ->
        {:advance, "done", "never", %{"result" => %{"handed_off" => false}}}

      d["when"] == "after_task" and fx.busy?(d) ->
        if r.state == "accepted", do: :unchanged, else: {:advance, "accepted", "waiting for the task to end"}

      true ->
        case fx.handoff(d) do
          {:ok, res} -> {:advance, "done", "handed off", %{"result" => res}}
          {:error, why} -> {:error, "handoff failed: " <> to_string(why)}
        end
    end
  end
end

defmodule Polianka.Records.Requests.Handoff.World do
  @moduledoc """
  Real effects of a handoff: the old `handoff` edge command (`Polianka.Edge.Commands.Lifecycle`, which runs
  `Answers.handoff_step` + `Handoff.decide`), applied once. `busy?/1` is false: the old op itself keeps an
  `after_task` handoff until the task ends, so the request only records it.
  """

  alias Polianka.Records.Requests.Edge

  def busy?(_d), do: false

  def handoff(d) do
    cmd = %{
      "op" => "handoff",
      "session" => d["session"],
      "topic" => d["topic"],
      "args" => %{"node" => d["session"], "when" => d["when"]},
      "records_request" => d["effect_key"]
    }

    Edge.apply_cmd(cmd)
  end
end

defmodule Polianka.Records.Requests.Reload do
  @moduledoc """
  Writer side of `reload` requests (home hub). relaunch_root, relaunch_stale and hub_run_approved write a request
  with the old request id; the owner (`machine:<host>` or `hub`, lane A) runs it. `dry_run` stays a pure read and
  writes nothing.

  A topic node whose link to the hub is down files its forwarded hub release (`Polianka.Actions.HubRelease`) here
  as well (recs.qnt `file` with REQ_RECORDS: filed whether or not the hub or the link is up): `file_on_node/6`
  writes it in the node store, writer and owner `node:<topic>`, with a deadline. `Polianka.Records.Link` pushes it
  when the link is up, and the hub (`arrived/3`) runs it as `_hub_run` under the same id, or refuses it once it is
  past its deadline (`past_deadline/0`); the node then fails it and wakes its requester (`refused/4`).
  """

  alias Polianka.Records.{Record, Requests}
  require Logger

  @kind "reload"
  @past "link down past the reload deadline"

  def kind, do: @kind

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
