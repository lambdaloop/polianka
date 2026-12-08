defmodule Polianka.Records.Requests.Gate do
  @moduledoc """
  Request before action for the old `spawn` and `handoff` edge commands (shared-edits entry E, rule 7).

  Callers of `Polianka.Edge.Runtime.handle/2` that take commands from outside (the topic node's hub link, the
  node's own hub tools, the CLI socket) pass them through `handle/3`. When this node holds the topic's store (a
  topic node: its runners own `spawn`/`handoff`), the command is
  written as a request (`Spawn.submit/6`, `Handoff.submit/6`) and the runner applies it. The caller waits a short,
  bounded time in its own process (never inside a shared GenServer) and gets the old reply shape when the request
  is final, else an accepted ack carrying `Requests.reply/1`.

  Lifecycle commands (`complete_session`, `kill`, `resume`, `pause`, `reopen_session`, `release`) on the topic node
  are the session's `session_run` want (`Polianka.Records.Requests.RunGate`).

  Everything else is applied directly: other ops, a command the runner itself applies (marked `records_request`),
  a node without the topic store (the hub). A request the store definitely did not write (a rejection, no store
  process) is logged and applied directly, so a records fault never blocks a command. A write with an unknown
  outcome (a timeout or a lost reply: it may still commit and the runner apply it) never runs the command here
  (rule 7): the gate reads the request back and follows it, or answers that the outcome is unknown so the caller
  resends with the same command id.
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

    wait_ms = Keyword.get(opts, :wait_ms, @wait_ms)

    with store when store != nil <- Keyword.get_lazy(opts, :store, fn -> store_for(topic) end),
         {:ok, req} <- request(kind, cmd, topic) do
      submit(store, kind, topic, req, wait_ms, fn -> apply_fun.(cmd) end)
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
    {:ok, %{sid: sid, waker: cmd["parent"], data: Map.put(data, "cmd", Map.delete(cmd, "records_request"))}}
  end

  defp request("handoff", cmd, _topic) do
    a = Map.merge(cmd["args"] || %{}, Map.take(cmd, ~w(node when)))

    case a["node"] || cmd["session"] do
      sid when is_binary(sid) and sid != "" ->
        {:ok, %{sid: sid, cid: cid(cmd), waker: cmd["session"], data: %{"when" => a["when"]}}}

      _ ->
        :old
    end
  end

  defp request(_kind, _cmd, _topic), do: :old

  # only a definite "not written" runs the old op: an unknown outcome follows the request, never runs the command
  defp submit(store, kind, topic, req, wait_ms, old) do
    case write(store, kind, topic, req) do
      {:ok, id} ->
        Logger.info("#{kind} #{req.sid}: request #{kind}:#{id} written")
        answer(kind, req.sid, Requests.wait(store, kind, id, wait_ms), id) |> wake_later(store, kind, id, topic, req)

      {:unknown, id, why} ->
        follow(store, kind, req.sid, id, why, wait_ms) |> wake_later(store, kind, id, topic, req)

      :not_written ->
        old.()
    end
  end

  defp cid(cmd), do: cmd["cmd_id"] || cmd["id"]

  # the caller stopped waiting before the end (queued): the end still reaches the asking session as a wake
  # (recs.qnt reqdone -> wake)
  defp wake_later(%{"queued" => true} = res, store, kind, id, topic, %{waker: w}) when is_binary(w) and w != "" do
    case safe(fn -> Requests.wake_when_final(store, @writer, {kind, id}, topic, w) end) do
      {:ok, {:ok, _}} -> :ok
      other -> Logger.warning("#{kind}: wake for #{kind}:#{id} to #{w} not written: #{inspect(other)}")
    end

    res
  end

  defp wake_later(res, _store, _kind, _id, _topic, _req), do: res

  defp write(store, kind, topic, req) do
    # every handoff command is its own request: a later choice is not the earlier record
    id = if kind == "spawn", do: req.sid, else: handoff_id(req.sid, req.cid)

    res =
      safe(fn ->
        case kind do
          "spawn" -> Spawn.submit(store, @writer, topic, req.sid, req.data)
          "handoff" -> Handoff.submit(store, @writer, topic, req.sid, req.data, id: id)
        end
      end)

    case res do
      {:ok, {:ok, %{id: id}}} ->
        {:ok, id}

      other ->
        if written?(other) == false do
          Logger.warning("#{kind} #{req.sid}: records write failed (#{inspect(other)}), running the old command")
          :not_written
        else
          Logger.warning("#{kind} #{req.sid}: records write #{kind}:#{id} outcome unknown (#{inspect(other)})")
          {:unknown, id, other}
        end
    end
  end

  # false only when the store answered that it wrote nothing (the rules rejected the op). Anything else may have
  # committed and is followed, never re-run: a timeout (lost reply), `:id_taken` (the request already exists), a
  # store that went down mid-call (`{:down, why}`, an exit, `:noproc`) or a raise.
  defp written?({:ok, {:error, why}}) when why in [:timeout, :id_taken], do: :unknown
  defp written?({:ok, {:error, {:down, _why}}}), do: :unknown
  defp written?({:ok, {:error, _why}}), do: false
  defp written?(_), do: :unknown

  # the write may have committed: never run the command here (the runner may already run it); follow the request
  # if it shows up, else tell the caller to resend with the same command id
  defp follow(store, kind, sid, id, why, wait_ms) do
    case await_request(store, kind, id, System.monotonic_time(:millisecond) + wait_ms) do
      nil ->
        %{
          "accepted" => false,
          "unknown" => true,
          "error" => "#{kind}: request #{kind}:#{id} outcome unknown (#{inspect(why)}), resend with the same command id"
        }

      _rec ->
        Logger.info("#{kind} #{sid}: request #{kind}:#{id} found after an unknown write")
        answer(kind, sid, Requests.wait(store, kind, id, wait_ms), id)
    end
  end

  defp await_request(store, kind, id, deadline) do
    case safe(fn -> Requests.get(store, kind, id) end) do
      {:ok, %Polianka.Records.Record{} = r} ->
        r

      _ ->
        left = deadline - System.monotonic_time(:millisecond)

        if left <= 0 do
          nil
        else
          receive do
          after
            min(100, left) -> :ok
          end

          await_request(store, kind, id, deadline)
        end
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

  defp safe(f) do
    {:ok, f.()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, why -> {:error, "exit: #{inspect(why)}"}
  end
end
