defmodule Polianka.Commands.Held do
  @moduledoc """
  Held commands of `Polianka.Commands.Queue` (step 09c): a command whose target is away (its `send` answers
  `{:error, :held}`) is parked, not retried. It does not count as an attempt, does not block other commands for
  the node and still expires by its deadline. `release/2` (the owner resumed) makes the parked commands
  ready again. Items that carry a `merge` fun (watch wakes) and are `follow_up` or `steer` are merged into one
  command first (a steer if any of them is a steer), so a resumed owner gets one message. The merged item keeps
  `members`, each answered under its own id.

  Also the queue's bounded memory of recent answers (`remember/3`): a command handed over again after its
  caller restarted gets the stored answer instead of a second send.
  """
  @done_max 200

  def parked?(i), do: Map.get(i, :held, false)
  def ids(i), do: Enum.map(members(i), & &1.id)

  @doc "The attempt answered `{:error, :held}`: park it (an owner resumed since the attempt began gets it again at once)."
  def park(st, i, now) do
    node = i.cmd["node"] || :none
    i = %{i | attempts: max(i.attempts - 1, 0), last_error: "held: target not live"}

    case Map.get(st.released, node) do
      r when is_integer(r) and r >= i.started ->
        %{st | items: [%{i | next_at: now + 100} | st.items], released: Map.delete(st.released, node)}

      _ ->
        for m <- members(i), m.reply_to, do: GenServer.cast(m.reply_to, {:cmd_held, m.id})
        %{st | items: st.items ++ [Map.put(i, :held, true)]}
    end
  end

  @doc "The node's parked items become ready, wakes merged into one."
  def release(st, node, now) do
    {mine, rest} = Enum.split_with(st.items, &(parked?(&1) and (&1.cmd["node"] || :none) == node))
    ready = mine |> Enum.sort_by(& &1.born) |> Enum.map(&%{Map.delete(&1, :held) | next_at: now}) |> merge()
    %{st | items: rest ++ ready, released: Map.put(st.released, node, now)}
  end

  defp merge(items) do
    {many, rest} =
      Enum.split_with(items, &(is_function(Map.get(&1, :merge), 1) and &1.cmd["class"] in ["follow_up", "steer"]))

    case many do
      [_, _ | _] ->
        first = hd(many)
        m = first.merge.(many)
        oldest = Enum.min_by(many, &(&1.born - &1.age_ms))

        [
          Map.merge(m, %{attempts: 0, next_at: first.next_at, born: oldest.born, age_ms: oldest.age_ms, last_error: nil})
          | rest
        ]

      _ ->
        items
    end
  end

  @doc "The item's own id and its merged members, each with the queue's answer routing."
  def members(i), do: Map.get(i, :members) || [%{id: i.id, reply_to: Map.get(i, :reply_to)}]

  @doc "Point the answer of `id` (the item or one of its members) at `to`."
  def retarget(%{members: ms} = i, id, to),
    do: %{i | members: Enum.map(ms, &if(&1.id == id, do: %{&1 | reply_to: to}, else: &1))}

  def retarget(i, _, to), do: %{i | reply_to: to}

  @doc "Keep the answer for `id` (newest `#{@done_max}` kept) so a resubmitted id is answered, not sent again."
  def remember(st, ids, result) do
    done = Enum.reduce(ids, st.done, &Map.put(&2, &1, {System.monotonic_time(:millisecond), result}))

    done =
      if map_size(done) > @done_max,
        do: done |> Enum.sort_by(fn {_, {t, _}} -> -t end) |> Enum.take(@done_max) |> Map.new(),
        else: done

    %{st | done: done}
  end
end
