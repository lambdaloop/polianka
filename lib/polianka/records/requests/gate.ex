defmodule Polianka.Records.Requests.Gate do
  @moduledoc """
  Request before action for the old `spawn` and `handoff` edge commands (shared-edits entry E, rule 7).

  Callers of `Polianka.Edge.Runtime.handle/2` that take commands from outside (the topic node's hub link, the
  node's own hub tools, the CLI socket) pass them through `handle/3`. When the topic's switch for the kind is
  `"new"` and this node holds the topic's store (a topic node: its runners own `spawn`/`handoff`), the command is
  written as a request (`Spawn.submit/6`, `Handoff.submit/6`) and the runner applies it. The caller waits a short,
  bounded time in its own process (never inside a shared GenServer) and gets the old reply shape when the request
  is final, else an accepted ack carrying `Requests.reply/1`.

  Lifecycle commands (`complete_session`, `kill`, `resume`, `pause`, `reopen_session`, `release`) on the topic node
  are the session's `session_run` want, always (`Polianka.Records.Requests.RunGate`).

  Everything else runs the old path unchanged: other ops, a command the runner itself applies (marked
  `records_request`), `"old"`/`"shadow"`, a node without the topic store (the hub). A switch that cannot be read
  or a request that cannot be written is logged and runs the old path, so a records fault never blocks a command.
  """

  require Logger

  alias Polianka.Records.Requests
  alias Polianka.Records.Requests.{Handoff, RunGate, Spawn}

  @ops %{"spawn" => "spawn", "handoff" => "handoff"}
  @run_ops ~w(complete_session kill resume pause reopen_session release)
  @writer "hub"
  @wait_ms 5_000

  @doc """
  Apply `cmd` with `apply_fun` (the old path) or through a request. Opts: `topic:` (default `cmd["topic"]`),
  `store:` (default the topic node's store), `wait_ms:` (5 000).
  """
  @spec handle(map, (map -> map), keyword) :: map
  def handle(cmd, apply_fun, opts \\ [])

  def handle(%{"op" => op} = cmd, apply_fun, opts)
      when is_map_key(@ops, op) and not is_map_key(cmd, "records_request") do
    kind = Map.fetch!(@ops, op)
    topic = cmd["topic"] || opts[:topic]

    with store when store != nil <- Keyword.get_lazy(opts, :store, fn -> store_for(topic) end),
         {:ok, "new"} <- safe_mode(store, kind, topic),
         {:ok, req} <- request(kind, cmd, topic),
         {:ok, id} <- write(store, kind, topic, req) do
      Logger.info("#{kind} #{req.sid}: request #{kind}:#{id} written")
      answer(kind, req.sid, Requests.wait(store, kind, id, Keyword.get(opts, :wait_ms, @wait_ms)), id)
    else
      _ -> apply_fun.(cmd)
    end
  end

  # lifecycle commands are the session's session_run want (RunGate); no switch: the record path always acts
  def handle(%{"op" => op} = cmd, apply_fun, opts) when op in @run_ops and not is_map_key(cmd, "records_request") do
    topic = cmd["topic"] || opts[:topic]

    case Keyword.get_lazy(opts, :store, fn -> store_for(topic) end) do
      nil -> apply_fun.(cmd)
      store -> RunGate.handle(store, topic, cmd, apply_fun, opts)
    end
  end

  def handle(cmd, apply_fun, _opts), do: apply_fun.(cmd)

  # a command the old op would refuse at once (no session) stays on the old path for its old error
  defp request("spawn", %{"session" => sid} = cmd, _topic) when is_binary(sid) and sid != "" do
    data = Map.take(cmd, ~w(model thinking effort prompt parent role explicit))
    # the request id is the session id, so a resent spawn is the same request
    {:ok, %{sid: sid, data: Map.put(data, "cmd", Map.delete(cmd, "records_request"))}}
  end

  defp request("handoff", cmd, _topic) do
    a = Map.merge(cmd["args"] || %{}, Map.take(cmd, ~w(node when)))

    case a["node"] || cmd["session"] do
      sid when is_binary(sid) and sid != "" -> {:ok, %{sid: sid, cid: cid(cmd), data: %{"when" => a["when"]}}}
      _ -> :old
    end
  end

  defp request(_kind, _cmd, _topic), do: :old

  defp cid(cmd), do: cmd["cmd_id"] || cmd["id"]

  defp write(store, kind, topic, req) do
    res =
      safe(fn ->
        case kind do
          "spawn" -> Spawn.submit(store, @writer, topic, req.sid, req.data)
          # every handoff command is its own request: a later choice is not the earlier record
          "handoff" -> Handoff.submit(store, @writer, topic, req.sid, req.data, id: handoff_id(req.sid, req.cid))
        end
      end)

    case res do
      {:ok, {:ok, rec}} ->
        {:ok, rec.id}

      other ->
        Logger.warning("#{kind} #{req.sid}: records write failed (#{inspect(other)}), running the old command")
        :error
    end
  end

  # one identity per command end to end: a resent command (same command id) is the same request; only a command
  # with no id gets a fresh one
  defp handoff_id(sid, cid) when is_binary(cid) and cid != "", do: "#{Handoff.id(sid)}:#{cid}"

  defp handoff_id(sid, _),
    do: "#{Handoff.id(sid)}:#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}"

  @doc "Ops this gate writes as requests."
  def gated?(%{"op" => op}), do: is_map_key(@ops, op) or op in @run_ops
  def gated?(_), do: false

  defp answer(kind, sid, %{state: "done"} = r, _id) do
    res = r.data["result"] || %{}

    case kind do
      "spawn" when res == %{"started" => false} -> ok(%{"session" => sid, "dup" => true})
      _ -> ok(Map.merge(%{"session" => sid}, res))
    end
  end

  defp answer(kind, sid, %{state: st} = r, id) when st in ["failed", "cancelled"] do
    Logger.warning("#{kind} #{sid}: request #{kind}:#{id} #{st}: #{r.reason}")
    %{"accepted" => false, "error" => "#{kind}: #{r.reason}", "request" => Requests.reply(r)}
  end

  defp answer("spawn", sid, %{state: "accepted", reason: "topic_not_running"} = r, _id),
    do: ok(%{"session" => sid, "queued" => true, "reason" => "topic_not_running", "request" => Requests.reply(r)})

  defp answer(_kind, sid, r, id),
    do: ok(%{"session" => sid, "queued" => true, "request" => Requests.reply(r) || %{id: id, state: "missing"}})

  defp ok(m), do: Map.put(m, "accepted", true)

  @doc "The topic's records store when this node is the topic's node (its runners act), else nil."
  def store_for(topic) do
    case Polianka.Config.get(:test_records_gate_store) do
      f when is_function(f, 1) -> f.(topic)
      _ -> node_store(topic)
    end
  end

  defp node_store(topic) do
    if is_binary(topic) and Polianka.TopicNode.Boot.config()[:id] == topic and
         Registry.lookup(Polianka.Topic.StoreRegistry, topic) != [],
       do: Polianka.Topic.Stores.via(topic)
  rescue
    ArgumentError -> nil
  end

  defp safe_mode(store, kind, topic) do
    case safe(fn -> Requests.mode(store, kind, topic) end) do
      {:ok, mode} ->
        {:ok, mode}

      {:error, why} ->
        Logger.warning("#{kind}: records switch unreadable on #{topic} (#{why}), running the old command")
        :error
    end
  end

  defp safe(f) do
    {:ok, f.()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, why -> {:error, "exit: #{inspect(why)}"}
  end
end
