defmodule Polianka.Topic.Tables.Heir do
  @moduledoc """
  The heir of the topic read tables (`Polianka.Topic.Tables`). It does nothing but hold ETS tables: when the owner
  dies, ETS hands the meta table and every per-topic table to this process instead of deleting them, so the rows stay
  readable and the topic servers keep folding into them. The next owner calls `reclaim/1` in its `init/1` and gets
  the tables back (`:ets.give_away/3`). It is a child of the core supervisor started before the owner, so it lives
  as long as the owner is restarted in turn. If the heir itself dies while the owner is up, the owner names a new one
  (`Tables` monitors it).
  """
  use GenServer

  @tag :topic_tables

  # A standalone heir (see ensure/0) gives way to the supervised one. The owner watches its heir and names the new one.
  # Another process can start a standalone heir between the stop above and the registration below (ensure/0 from a
  # racing caller): stop that one too and try again, instead of failing the supervised start with already_started.
  def start_link(_), do: start_link_when_free(3)

  defp start_link_when_free(tries) do
    with pid when is_pid(pid) <- pid(), do: stop_standalone(pid)

    case GenServer.start_link(__MODULE__, nil, name: __MODULE__) do
      {:error, {:already_started, pid}} when tries > 1 ->
        stop_standalone(pid)
        start_link_when_free(tries - 1)

      other ->
        other
    end
  end

  defp stop_standalone(pid) do
    GenServer.stop(pid, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end

  @doc "The heir process, nil when there is none."
  def pid, do: Process.whereis(__MODULE__)

  @doc "The data of the `ETS-TRANSFER` message the tables arrive with."
  def tag, do: @tag

  @doc """
  The heir pid, started when missing (hot-loaded node: it is not in the tree yet). A child of the core supervisor when
  there is one, else on its own and unlinked, so it outlives the process that happened to need it first. Never call
  this from an `init/1` run by that supervisor.
  """
  def ensure do
    pid() || start()
  end

  defp start do
    if Process.whereis(Polianka.Core.Supervisor) do
      Supervisor.start_child(Polianka.Core.Supervisor, %{id: __MODULE__, start: {__MODULE__, :start_link, [nil]}})
    else
      GenServer.start(__MODULE__, nil, name: __MODULE__)
    end

    pid()
  catch
    :exit, _ -> pid()
  end

  @doc "Give every table the heir holds to `owner`. Returns how many (0 when there is no heir)."
  def reclaim(owner) do
    case pid() do
      nil -> 0
      heir -> GenServer.call(heir, {:give_back, owner}, 5_000)
    end
  catch
    :exit, _ -> 0
  end

  @impl true
  def init(_), do: {:ok, nil}

  @impl true
  def handle_call({:give_back, owner}, _from, st) do
    mine = for t <- :ets.all(), :ets.info(t, :owner) == self(), do: t
    Enum.each(mine, &:ets.give_away(&1, owner, :reclaimed))
    {:reply, length(mine), st}
  end

  # the ETS-TRANSFER of a table whose owner died: it is ours now, `give_back` finds it by owner
  @impl true
  def handle_info(_msg, st), do: {:noreply, st}
end
