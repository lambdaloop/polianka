defmodule Polianka.TopicLink.Forward do
  @moduledoc """
  The one rule for who numbers the events of a topic a topic node owns: the node. The hub never gives a seq to an
  event of such a topic, because its copy is the node's own log replayed (`Replica`): a seq the hub took would be a
  seq the node's next event also has, and the two logs differ for good (`{:seq_conflict, ...}`, a parked link, or
  worse, the node's event silently skipped as "already there").

  `EventStore.append/4` and `append_with_entities/5` of the core store call `guard/4` first. For a topic the owner
  catalog gives to a node it answers `{:forwarded, result}`: the events went to the node over its link (`append`
  frame), the node appended them, and the call returned once the hub's copy holds them (so the seqs it returns are
  the node's, and the caller folds them as it folds any append); a copy still behind after the timeout is logged and
  the call still answers the node's seqs, so no caller writes the same events twice. For every other topic it answers `:local`.

  A node that is not linked answers `{:error, {:topic_node_down, text}}`: there is no fallback to writing locally.
  A node that predates the `append` frame (no capability in its `hello`) gets the old direct write and a loud log
  line, until it is restarted onto a build that has the frame.

  The owner lookup is cached for `@ttl_ms` per topic in an ETS table the Hub owns; `Catalog.put/3` and `put_many/3`
  drop it.
  """
  require Logger

  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.TopicLink.{Catalog, Hub, Owner}

  @table :polianka_topic_owned
  @ttl_ms 1_000
  @wait_ms 20

  @doc "The ETS table (created by the Hub)."
  def table, do: @table

  @doc """
  `:local` when the hub may write `topic` itself, `{:forwarded, {:ok, seqs} | {:error, reason}}` when it went to the
  topic's node. Only the default core store is guarded: a node's own store is its own.
  """
  @spec guard(term, String.t(), [map], timeout) :: :local | {:forwarded, {:ok, [term]} | {:error, term}}
  def guard(store, topic, events, timeout) do
    if store == EventStore and Owner.enabled?() and node_owned?(topic) do
      forward(topic, events, timeout)
    else
      :local
    end
  end

  @doc """
  Records (lane D1): how a message for `topic` travels. `:records` when the topic's `message` switch is `new` (the
  hub stores a `message` request owned by the node and no longer sends `cmds`/`append` frames for it), `:shadow` when
  it is `shadow` (old path delivers, a record follows), `:old` otherwise and for hub-owned topics.
  `caps`: the node's last hello caps; mode `new` is `:old` while they lack `records/1:message` (c13 rule 5). `:any`
  (node side) skips the check.
  """
  @spec message_route(term, String.t(), Enumerable.t() | nil | :any) :: :old | :shadow | :records
  def message_route(store, topic, caps \\ :any) do
    alias Polianka.Records.Switch

    mode =
      if caps == :any,
        do: Switch.mode(store, "message", topic),
        else: Switch.link_mode(store, "message", topic, caps)

    case mode do
      "new" -> :records
      "shadow" -> :shadow
      _ -> :old
    end
  rescue
    e ->
      Logger.error("topic #{topic}: message switch unreadable, using the old path: #{Exception.message(e)}")
      :old
  end

  @doc "Does a topic node own `topic` (cached, flag off: false)?"
  @spec node_owned?(String.t()) :: boolean
  def node_owned?(topic) do
    now = System.monotonic_time(:millisecond)

    case lookup(topic) do
      {:ok, owned, at} when now - at < @ttl_ms ->
        owned

      _ ->
        owned = read_owner(topic)
        put(topic, owned, now)
        owned
    end
  end

  @doc "Forget the cached owners (the catalog changed)."
  def invalidate do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp read_owner(topic) do
    match?(%{"owner" => "topic_node"}, Catalog.get!(EventStore, topic))
  rescue
    # an unreadable catalog must not stop every append of the hub: the routing code reads it strictly
    e ->
      Logger.error("topic #{topic}: owner row unreadable, treating the topic as hub-owned: #{Exception.message(e)}")
      false
  end

  defp lookup(topic) do
    case :ets.lookup(@table, topic) do
      [{_, owned, at}] -> {:ok, owned, at}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp put(topic, owned, at) do
    :ets.insert(@table, {topic, owned, at})
  rescue
    ArgumentError -> :ok
  end

  defp forward(topic, events, timeout) do
    events = EventStore.stamp_ids(events)

    case Hub.forward(Hub, topic, events, timeout) do
      {:ok, seqs} -> {:forwarded, await_replica(topic, seqs, timeout)}
      {:error, _} = e -> {:forwarded, e}
      :no_cap -> legacy(topic)
    end
  end

  # the node predates the `append` frame: write as before, loudly (the race that parks the link stays until the
  # node is restarted)
  defp legacy(topic) do
    if :ets.insert_new(@table, {{:warned, topic}, true, System.monotonic_time(:millisecond)}) do
      Logger.error(
        "topic #{topic}: its node cannot take events from the hub (no `append` capability): " <>
          "the hub writes them itself, which can park the link; restart the node on a current build"
      )
    end

    :local
  rescue
    ArgumentError -> :local
  end

  # The node answered with its seqs: the call returns when the replica holds them, so the caller can read its own
  # write. A replica still behind at the deadline is not a failed write: the node stored the events (it is the truth)
  # and the replica follows. An error here made callers retry and append the same result again (seven copies of one
  # `command.result` on 12-04).
  @doc false
  def await_replica(topic, seqs, timeout, last_seq \\ &Reader.last_seq(EventStore, &1)) do
    case seqs |> Enum.filter(&is_integer/1) |> Enum.max(fn -> 0 end) do
      0 ->
        {:ok, seqs}

      top ->
        unless wait_for(topic, top, now() + timeout, last_seq),
          do:
            Logger.warning(
              "topic #{topic}: the node stored seq #{top}, the hub's replica is still behind after #{timeout} ms"
            )

        {:ok, seqs}
    end
  end

  defp wait_for(topic, top, deadline, last_seq) do
    cond do
      match?(n when is_integer(n) and n >= top, last_seq.(topic)) ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(@wait_ms)
        wait_for(topic, top, deadline, last_seq)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
