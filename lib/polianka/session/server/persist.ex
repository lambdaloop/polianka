defmodule Polianka.Session.Server.Persist do
  @moduledoc "The session state file: read, write, recover and cost seeding."

  require Logger
  alias Polianka.EdgeLink.Native.Turn
  alias Polianka.Harness.Jcode.Acks
  alias Polianka.Session.Server.{Data, Msg}
  alias Polianka.TopicNode.HubSessions

  # One file per session: workers of an adopted topic share the manager's home
  # (and daemon), so a per-home file would hand them the manager's jcode session.
  def state_file(d), do: Path.join(d.home, "polianka-session.#{d.id}.json")

  # the per-home file (older nodes; the retired TS hand-over wrote it for the session it
  # adopted): read only when it names this session, or names none and this
  # session was adopted into that home
  def legacy_file(d), do: Path.join(d.home, "polianka-session.json")

  def read_state(d) do
    case read_json(state_file(d)) do
      %{} = m ->
        m

      nil ->
        case read_json(legacy_file(d)) do
          %{"id" => id} = m when id == d.id -> m
          %{} = m when not is_map_key(m, "id") and d.adopted -> m
          _ -> hub_era(d)
        end
    end
  end

  # a topic node with no row for this session: the hub-era row (a topic moved before the export carried it),
  # never a fresh jcode session in its place. A hub-era jcode session whose file is gone is named here; the
  # attach then fails and the session parks (Lifecycle), it is not swapped.
  defp hub_era(d) do
    case HubSessions.import(d.id, state_file(d)) do
      %{"jsid" => jsid} = m when is_binary(jsid) and is_binary(d.home) ->
        file = Path.join([d.home, "sessions", jsid <> ".json"])

        if not File.exists?(file),
          do:
            Logger.error(
              "session #{d.id}: hub-era jcode session #{jsid} has no file #{file}: it parks, no fresh session"
            )

        m

      m ->
        m
    end
  end

  def read_json(f),
    do:
      (case Polianka.Persist.get(:session_state, f) do
         m when m == %{} -> nil
         m -> m
       end)

  # Restore jsid, follow-ups and turns (an old file's "outbox" is ignored:
  # edge.db is the outbox now).
  def recover(d) do
    case read_state(d) do
      %{} = s ->
        %{
          d
          | jsid: s["jsid"],
            follow_ups:
              :queue.from_list(
                for(m <- s["follow_ups"] || [], is_binary(m) or (is_map(m) and is_binary(m["text"])), do: m)
              ),
            turns: s["turns"] || 0,
            bg: MapSet.new(for(t <- s["bg"] || [], is_binary(t), do: t))
        }
        |> restore_maps(s)

      nil ->
        d
    end
  end

  def map_or(%{} = m, _), do: m
  def map_or(_, default), do: default

  def restore_maps(d, s) do
    d
    |> Map.put(:dirty_resumed, s["dirty_resumed"])
    |> Map.put(
      :inflight,
      for(m <- s["inflight"] || [], is_binary(m) or (is_map(m) and is_binary(m["text"])), Msg.replayable?(m), do: m)
      |> Msg.cap_inflight()
    )
    |> Map.put(:bg_names, map_or(s["bg_names"], %{}))
    |> Map.put(:errored_attempts, if(is_integer(s["errored_attempts"]), do: s["errored_attempts"], else: 0))
    |> Map.put(:interrupted, map_or(s["interrupted"], nil))
    |> Map.put(:seen_cmds, for(c <- List.wrap(s["seen_cmds"]), is_binary(c), do: c))
    |> Acks.restore(s["harness"])
    |> seed_cost(s["cost"])
  end

  # Only on state transitions (connect, send, follow-up, turn end), never per streamed event.
  # Persist :session_state is :sync: committed in edge_state.db before this returns (in flight
  # inputs and the command dedupe set depend on it).
  def write_state(d, state \\ nil) do
    Acks.cursor(d)

    data = %{
      id: d.id,
      jsid: d.jsid,
      working: state in [:working, :waiting_ask],
      follow_ups: :queue.to_list(d.follow_ups),
      turns: d.turns,
      bg: Enum.to_list(d.bg),
      bg_names: Map.get(d, :bg_names, %{}),
      dirty_resumed: Map.get(d, :dirty_resumed),
      cost: cost_state(Map.get(d, :turn)),
      inflight: Map.get(d, :inflight, []),
      errored_attempts: Map.get(d, :errored_attempts, 0),
      interrupted: Map.get(d, :interrupted),
      clean: Map.get(d, :clean_exit, false),
      seen_cmds: Enum.take(Map.get(d, :seen_cmds, []), -Data.seen_cmds_max()),
      adopt_checked: Map.get(d, :adopt_checked),
      harness: Acks.persist(d),
      relaunch: Map.get(d, :relaunch)
    }

    case Polianka.Persist.put(:session_state, state_file(d), data) do
      :ok ->
        :ok

      e ->
        Logger.error("session #{d.id}: state write failed: #{inspect(e)}")
        e
    end
  end

  # running cost and served model, persisted so a restart does not reset them to $0 / unknown
  @doc false
  def cost_state(nil), do: nil

  def cost_state(%Turn{cost: c} = t) do
    %{
      "total" => c.total,
      "by_model" => c.by_model,
      "unpriced" => c.unpriced,
      "tokens" => c.tokens,
      "model" => t.model,
      "provider" => t.provider
    }
  end

  @doc false
  def seed_cost(d, %{} = s) do
    num = fn v -> if is_number(v), do: v, else: 0 end
    nums = fn m -> if is_map(m), do: for({k, v} <- m, is_number(v), into: %{}, do: {k, v}), else: %{} end

    c = %Polianka.EdgeLink.Native.Cost{
      total: num.(s["total"]) / 1,
      by_model: nums.(s["by_model"]),
      unpriced: nums.(s["unpriced"]),
      tokens: num.(s["tokens"])
    }

    t = Turn.new(model: s["model"], provider: s["provider"])
    Map.put(d, :turn, %{t | cost: c, cost_at_start: c.total, tokens_at_start: c.tokens})
  end

  def seed_cost(d, _), do: d
end
