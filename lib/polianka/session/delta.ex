defmodule Polianka.Session.Delta do
  @moduledoc """
  Live text of the direct event path (step 21). Under `Events.Sink.Local` a text delta is never stored (the assembled
  `text_done` is) and does not go through any other process: the session coalesces deltas here (50 ms or 4 KB, the
  `EdgeLink.Client` rule) and publishes the batch on the page's PubSub topic `"node:" <> sid` itself, in the shape
  `EdgeLink.Native.relay_delta/3` always sent. `d.delta` is the text waiting.
  """
  @flush_ms 50
  @max_bytes 4_096

  @doc "Add the text of a link-shaped delta event; the batch goes out on a timer or when it is large."
  def add(d, %{"payload" => %{"text" => t}}) when is_binary(t) do
    acc = Map.get(d, :delta, "")
    if acc == "", do: Process.send_after(self(), :flush_delta, @flush_ms)
    d = Map.put(d, :delta, acc <> t)
    if byte_size(d.delta) >= @max_bytes, do: flush(d), else: d
  end

  def add(d, _), do: d

  @doc "Publish what is waiting (the `:flush_delta` timer, or before any stored event so the order holds)."
  def flush(d) do
    case Map.get(d, :delta, "") do
      "" ->
        d

      t ->
        ev = %{"ev" => "text_delta", "text" => t}
        Phoenix.PubSub.broadcast(Polianka.PubSub, "node:" <> d.id, {:stream, d.id, ev})
        Polianka.Events.LiveOut.relay(d.id, ev)

        Map.put(d, :delta, "")
    end
  end
end
