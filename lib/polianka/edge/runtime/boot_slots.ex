defmodule Polianka.Edge.Runtime.BootSlots do
  @moduledoc """
  The node's boot slots: at most `cap/0` topic roots start at once across the node, whichever topic's boot starts
  them (the node boot, or a topic whose jcode attaches after a restart). A topic edge holds a slot from the start of
  its boot root until that start finishes (`Roots.io_finished/4` releases it). The holders are `{topic, pid}` in the
  node's mirror table; a holder whose edge died is dropped on the next change, so a crash never leaks a slot.
  """
  alias Polianka.Edge.Runtime.Mirror

  @cap 4
  @key :boot_root_slots

  @doc "How many topic roots may start at once across the node."
  def cap, do: @cap

  @doc "Take a slot for the calling topic edge's root: `:ok`, or `:full` while `cap/0` live holders have one."
  def acquire(%{mirror: nil}), do: :ok

  def acquire(st) do
    change(st.mirror, fn live ->
      cond do
        {st.topic, self()} in live -> {:ok, live}
        length(live) < @cap -> {:ok, [{st.topic, self()} | live]}
        true -> {:full, live}
      end
    end)
  end

  @doc "Give the calling topic edge's slot back (its root start finished)."
  def release(%{mirror: nil}), do: :ok

  def release(st) do
    change(st.mirror, fn live -> {:ok, Enum.reject(live, &(&1 == {st.topic, self()}))} end)
  end

  # the holders are read and written under a :global lock, so two topic edges never both take the last slot
  defp change(tab, f) do
    :global.trans(
      {{__MODULE__, tab}, self()},
      fn ->
        old = Mirror.mget(tab, @key) || []
        {reply, new} = f.(Enum.filter(old, fn {_topic, pid} -> Process.alive?(pid) end))
        Mirror.mput(tab, @key, new)
        reply
      end,
      [node()]
    )
  end
end
