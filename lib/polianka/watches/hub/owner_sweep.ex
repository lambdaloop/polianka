defmodule Polianka.Watches.Hub.OwnerSweep do
  @moduledoc false
  # Ends the armed watches whose owner session is over. A session that completed or stopped ends its watches at once.
  # A session that no runtime on this edge holds (gone) ends them after @gone_sweeps sweeps in a row, so a session that
  # comes back after a relaunch keeps its watches. The owner states are read in a task, so a slow runtime never blocks
  # the hub; the states come back as {:owner_states, states}. A read that fails counts as live: no watch is ended on
  # an error.
  require Logger

  @gone_sweeps 10

  @doc false
  def maybe_start(st) do
    read = Map.get(st.cfg, :owner_state)
    interval = Map.get(st.cfg, :owner_sweep_ms, 60_000)
    t = st.cfg.now.()

    cond do
      not is_function(read, 1) ->
        st

      Map.get(st, :owner_inflight, false) or t - Map.get(st, :owner_swept_at, 0) < interval ->
        st

      true ->
        owners = st.armed |> Enum.map(fn {_, a} -> a.owner end) |> Enum.reject(&is_nil/1) |> Enum.uniq()
        st = Map.put(st, :owner_swept_at, t)

        if owners == [] do
          st
        else
          hub = self()
          read_task = fn -> send(hub, {:owner_states, Map.new(owners, &{&1, state_of(read, &1)})}) end

          case Task.Supervisor.start_child(Polianka.Tasks, read_task) do
            {:ok, _} ->
              Map.put(st, :owner_inflight, true)

            {:error, why} ->
              Logger.warning("owner sweep not started: #{inspect(why)}")
              st
          end
        end
    end
  end

  @doc false
  def result(st, states) do
    gone = Map.get(st, :owner_gone, %{})
    st = st |> Map.put(:owner_inflight, false) |> Map.put(:owner_gone, Map.take(gone, Map.keys(states)))
    Enum.reduce(states, st, fn {owner, state}, st -> judge(st, owner, state) end)
  end

  defp state_of(read, owner) do
    read.(owner)
  catch
    kind, why ->
      Logger.warning("owner sweep read for #{owner} failed, treated as live: #{inspect({kind, why}, limit: 5)}")
      :live
  end

  defp judge(st, owner, :completed), do: end_owner(st, owner, "completed")
  defp judge(st, owner, :ended), do: end_owner(st, owner, "stopped")

  defp judge(st, owner, :gone) do
    n = Map.get(st.owner_gone, owner, 0) + 1

    if n >= @gone_sweeps,
      do: end_owner(st, owner, "is gone"),
      else: %{st | owner_gone: Map.put(st.owner_gone, owner, n)}
  end

  defp judge(st, owner, _live), do: %{st | owner_gone: Map.delete(st.owner_gone, owner)}

  defp end_owner(st, owner, why) do
    for {_id, %{owner: ^owner, pid: pid, w: w}} <- st.armed, get_in(w, ["spec", "on_owner_end"]) != "keep" do
      GenServer.cast(pid, {:owner_ended, why})
    end

    %{st | owner_gone: Map.delete(st.owner_gone, owner)}
  end
end
