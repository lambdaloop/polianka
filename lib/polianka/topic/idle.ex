defmodule Polianka.Topic.Idle do
  @moduledoc """
  What keeps a topic cell alive (step 20). `server_holders/1` runs inside `Topic.Server` (so the answer is
  atomic with the stop), `external_holders/1` runs in the cell's idle watcher.

  Holders: a live session, an armed watch, a subscriber (LiveView), a pending or unfinished command, a parked
  tool call or an await waiter. Idle stop must never stop a topic with one of these.
  """
  alias Polianka.Commands.Queue
  require Logger

  @done ["ok", "failed", "error", "expired", "dead"]

  @doc "Reasons held by the server's own state. `[]` means nothing in the server needs it."
  def server_holders(st) do
    tools = Map.get(st, :tools) || %{}

    [
      map_size(Map.get(tools, :parked, %{})) > 0 and :parked_tool,
      map_size(Map.get(tools, :parked_reqs, %{})) > 0 and :parked_tool,
      map_size(Map.get(st, :waiters, %{})) > 0 and :waiter,
      map_size(Map.get(st, :appends, %{})) > 0 and :append_in_flight,
      Enum.any?(Map.get(st, :commands, %{}), fn {_, c} -> c["status"] not in @done end) and :open_command,
      Map.get(st, :native) != nil and native_up?(st) and :edge_link
    ]
    |> Enum.filter(& &1)
    |> Enum.uniq()
  end

  @doc """
  `{:stop, :normal, :stopped, st}` when nothing holds the server, else `{:reply, {:busy, reasons}, st}`.
  `terminate/2` writes the checkpoint, so the stop is always after a fresh one.
  """
  def server_stop(st) do
    case server_holders(st) do
      [] ->
        # R3: a stop writes down why (the topic cell ended because nothing held it)
        Logger.info("edge cause: kind=holder_gone topic=#{inspect(Map.get(st, :topic))} detail=idle_stop_no_holders")
        {:stop, :normal, :stopped, st}

      why ->
        {:reply, {:busy, why}, st}
    end
  end

  @doc "Reasons held outside the server: subscribers, live sessions, armed watches, queued commands."
  def external_holders(topic) do
    [
      subscribers?(topic) and :subscriber,
      session?(topic) and :live_session,
      armed_watch?(topic) and :armed_watch,
      queued?(topic) and :pending_command
    ]
    |> Enum.filter(& &1)
  end

  defp native_up?(st) do
    case Polianka.EdgeLink.Hub.edges() do
      %{} = m -> match?(%{up: true}, Map.get(m, st.native))
      _ -> false
    end
  catch
    _, _ -> false
  end

  defp subscribers?(topic) do
    Process.whereis(Polianka.PubSub) != nil and
      (Registry.lookup(Polianka.PubSub, "topic:" <> topic) != [] or Registry.lookup(Polianka.PubSub, topic) != [])
  catch
    _, _ -> false
  end

  defp session?(topic) do
    case Polianka.Topic.slim_rows(topic, "sessions", 2_000) do
      {:ok, rows} -> Enum.any?(rows, &(Registry.lookup(Polianka.Registry, {:session, &1["id"]}) != []))
      _ -> true
    end
  end

  defp armed_watch?(topic) do
    case Polianka.Edge.Runtime.Hosts.watches(topic) do
      nil -> false
      pid -> GenServer.call(pid, :armed, 1_000) != []
    end
  catch
    _, _ -> true
  end

  defp queued?(topic) do
    case Queue.whereis(topic) do
      pid when is_pid(pid) -> Queue.snapshot(topic) != []
      _ -> false
    end
  catch
    _, _ -> true
  end
end
