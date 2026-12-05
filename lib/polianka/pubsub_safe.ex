defmodule Polianka.PubSubSafe do
  @moduledoc """
  Subscribe without crashing while PubSub restarts. A PubSub crash kills its linked
  subscribers; when the supervisor restarts one before PubSub is back, a plain
  `subscribe` raises and the restart loop can exhaust the parent's budget. Callers
  retry on `:error` (see `retry_ms/0`).
  """

  @pubsub Polianka.PubSub

  def subscribe(channel) do
    if Process.whereis(@pubsub) do
      Phoenix.PubSub.subscribe(@pubsub, channel)
    else
      :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  def retry_ms, do: 200

  @doc "Unsubscribe without crashing: `:error` while PubSub is down (the subscription is gone with it)."
  def unsubscribe(channel) do
    if Process.whereis(@pubsub), do: Phoenix.PubSub.unsubscribe(@pubsub, channel), else: :error
  rescue
    ArgumentError -> :error
  catch
    :exit, _ -> :error
  end

  @doc "Broadcast without crashing: `{:error, _}` (counted as `pubsub:lost`) while PubSub is down or restarting."
  def broadcast(channel, msg) do
    result = if Process.whereis(@pubsub), do: Phoenix.PubSub.broadcast(@pubsub, channel, msg), else: {:error, :down}
    if result != :ok, do: Polianka.Counters.fallback("pubsub:lost", channel)
    result
  catch
    :exit, _ ->
      Polianka.Counters.fallback("pubsub:lost", channel)
      {:error, :down}
  end
end
