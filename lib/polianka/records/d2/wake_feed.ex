defmodule Polianka.Records.D2.WakeFeed do
  @moduledoc """
  The manager's side of `wake` records (lane D2, prop ManagerSeesOutcome: wakes are records read by cursor).

  The manager reads open wake requests after its cursor, handles them, and then moves the cursor. A crash of the
  reader before `ack/2` loses nothing: the next `read/2` returns the same wakes again. The node's
  `Polianka.Records.D2.WakeReconciler` marks a wake done once the cursor passed it.

  Card wakes (`"card:<ask>"`) are not in the feed: they are sent to the manager's session as a message and are
  done when the session took that message.
  """

  alias Polianka.Records.{Record, Store}

  @reader "manager:wakes"
  @open ["new", "accepted", "running"]

  @doc "The cursor reader name of the manager's wake feed."
  def reader, do: @reader

  @doc "Open wakes after the manager's cursor: `{wakes, next_cursor}`. Pass `next_cursor` to `ack/3` once handled."
  def read(store, limit \\ 100) do
    from = Store.cursor(store, @reader, Store.store_id(store))
    {recs, next} = Store.since(store, from, [kinds: ["wake"], half: "request"], limit)
    {Enum.filter(recs, &feed?/1), next}
  end

  @doc "Move the manager's cursor to `next` (from `read/2`)."
  def ack(store, next), do: Store.put_cursor(store, @reader, Store.store_id(store), next)

  @doc "Did the manager's cursor pass wake record `r`?"
  def taken?(store, %Record{seq: seq}) when is_integer(seq),
    do: Store.cursor(store, @reader, Store.store_id(store)) >= seq

  def taken?(_store, _r), do: false

  defp feed?(%Record{id: "card:" <> _}), do: false
  defp feed?(%Record{state: s}), do: s in @open
end
