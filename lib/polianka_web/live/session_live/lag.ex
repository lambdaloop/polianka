defmodule PoliankaWeb.SessionLive.Lag do
  @moduledoc """
  The session page's view of its topic's lag (spec item 5). Every `@tick_ms` a task reads
  `Polianka.Topic.Lag.of/1` off the LiveView process and sends the reading back. A stale reading shows
  "Behind by N events or Ns" and refetches the page (`Refresh.resync/1`), at most once per `@refetch_ms`.
  """
  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]
  alias Polianka.Topic.Lag, as: TopicLag
  alias PoliankaWeb.SessionLive.{Model, Refresh}

  @tick_ms 2_000
  @refetch_ms 10_000

  @doc false
  def watch(socket) do
    if connected?(socket) do
      Process.send_after(self(), :lag_tick, @tick_ms)

      socket
      |> assign(lag: nil, lag_refetch_at: nil)
      |> attach_hook(:lag, :handle_info, &info/2)
    else
      assign(socket, lag: nil, lag_refetch_at: nil)
    end
  end

  @doc false
  def info(:lag_tick, socket) do
    Process.send_after(self(), :lag_tick, @tick_ms)

    case socket.assigns do
      %{nid: nid, node: %{} = node} ->
        case Model.topic_id(node) do
          tid when is_binary(tid) ->
            pid = self()
            Task.Supervisor.start_child(Polianka.Tasks, fn -> send(pid, {:lag, nid, TopicLag.of(tid)}) end)

          _ ->
            :ok
        end

      _ ->
        :ok
    end

    {:halt, socket}
  end

  def info({:lag, nid, lag}, socket) do
    socket =
      if nid == socket.assigns.nid do
        socket = assign(socket, :lag, lag)
        now = now_ms()

        if refetch?(lag, socket.assigns[:lag_refetch_at], now) do
          socket |> assign(:lag_refetch_at, now) |> Refresh.resync()
        else
          socket
        end
      else
        socket
      end

    {:halt, socket}
  end

  def info(_msg, socket), do: {:cont, socket}

  @doc "The 'behind' line for a stale reading, nil otherwise."
  def hint(%{stale: true, lag_seqs: n, lag_ms: ms}), do: "Behind by #{n} events or #{div(ms, 1000)}s"
  def hint(_lag), do: nil

  @doc false
  def refetch?(%{stale: true}, last, now), do: is_nil(last) or now - last >= @refetch_ms
  def refetch?(_lag, _last, _now), do: false

  defp now_ms, do: System.os_time(:millisecond)
end
