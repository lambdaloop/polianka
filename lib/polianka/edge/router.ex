defmodule Polianka.Edge.Router do
  @moduledoc """
  Routes an edge message to its topic's `Polianka.Edge.TopicEdge` (step 10). Stateless: no process, no state.

  An edge instance is the name of its `Polianka.Edge.Node` (default `Polianka.Edge.Runtime`). `inst/1` finds it from
  a name, the node's pid or a topic edge's pid. The topic of a message is, in this order: the topic of the
  session row it names, the `"topic"` of the command, the topic of its parent's row, else `""` (the edge of
  sessions and commands without a topic). Two topic edges never call each other: a message for another topic goes
  through `call/4` / `cast/3`, which only ever wait on one edge.
  """
  alias Polianka.Edge.Node.Topics
  alias Polianka.Edge.{SessionTable, TopicEdge, TopicSup}

  @call_ms 5_000

  @family_atoms %{
    "Message" => :message,
    "Model" => :model,
    "Asks" => :asks,
    "Access" => :access,
    "Review" => :review,
    "Autonomy" => :autonomy,
    "Docs" => :docs,
    "Lifecycle" => :lifecycle
  }

  @doc "Command family of `cmd` (`:unknown` for an op nobody handles)."
  @spec family(map | String.t()) :: atom
  def family(%{"op" => op}), do: family(op)

  def family(op) when is_binary(op) do
    case Polianka.Edge.Commands.family(op) do
      nil -> :unknown
      mod -> Map.fetch!(@family_atoms, mod |> Module.split() |> List.last())
    end
  end

  def family(_), do: :unknown

  @doc "Topic a command names (`nil` when it names none)."
  @spec topic_of(map) :: String.t() | nil
  def topic_of(%{"topic" => t}) when is_binary(t), do: t
  def topic_of(_), do: nil

  @doc "Does the command name a topic?"
  @spec enabled?(map) :: boolean
  def enabled?(cmd), do: topic_of(cmd) != nil

  # ------------------------------------------------------------ instance

  @doc "The instance name of a node name, a node pid or a topic edge pid (`nil` when unknown)."
  @spec inst(atom | pid | nil) :: atom | nil
  def inst(server) when is_atom(server), do: server

  def inst(server) when is_pid(server) do
    case Process.info(server, :registered_name) do
      {:registered_name, name} when is_atom(name) -> name
      _ -> edge_inst(server)
    end
  end

  def inst(_), do: nil

  defp edge_inst(pid) do
    Enum.find_value(Registry.keys(Polianka.Registry, pid), fn
      {:topic_edge, inst, _} -> inst
      _ -> nil
    end)
  end

  # ------------------------------------------------------------ topic of a message

  @doc "The topic whose edge owns `to`: `{:topic, t}`, `{:sid, sid}` or a command map."
  @spec topic_for(atom, {:topic, String.t() | nil} | {:sid, String.t() | nil} | map) :: String.t()
  def topic_for(_inst, {:topic, t}), do: t || ""
  def topic_for(inst, {:sid, sid}), do: row_topic(inst, sid) || ""

  def topic_for(inst, %{} = cmd) do
    row_topic(inst, cmd["session"] || cmd["node"]) || topic_of(cmd) || row_topic(inst, cmd["parent"]) ||
      spawn_own_topic(cmd) || ""
  end

  # a spawn naming no topic and no known parent starts a topic of its own: the row's topic is its session id
  # (Commands.Lifecycle.spawn_row), so the command goes to that topic's edge, not to the edge ""
  defp spawn_own_topic(%{"op" => "spawn", "session" => sid}) when is_binary(sid) and sid != "", do: sid
  defp spawn_own_topic(_), do: nil

  defp row_topic(_inst, sid) when not is_binary(sid), do: nil

  defp row_topic(inst, sid) do
    case SessionTable.get(SessionTable.table_for(inst), sid) do
      %{} = r -> r["topic"] || ""
      _ -> nil
    end
  end

  # ------------------------------------------------------------ edges

  @doc "The topic edge pid of `topic` in `inst` (nil when not started)."
  @spec whereis(atom, String.t()) :: pid | nil
  def whereis(inst, topic) do
    case Registry.lookup(Polianka.Registry, {:topic_edge, inst, topic}) do
      [{pid, _}] -> pid
      _ -> nil
    end
  end

  @doc "Every started topic edge pid of `inst`."
  @spec edges(atom) :: [pid]
  def edges(inst) do
    Polianka.Registry
    |> Registry.select([{{{:topic_edge, :"$1", :_}, :"$2", :_}, [{:==, :"$1", inst}], [:"$2"]}])
  end

  @doc "The topic edge of `to`, started when needed: `{:ok, pid}` or `{:error, why}`."
  @spec edge(atom | pid, term) :: {:ok, pid} | {:error, term}
  def edge(server, to), do: ensure(inst(server), to, 20)

  defp ensure(nil, _to, _tries), do: {:error, :no_supervisor}

  defp ensure(inst, to, tries) do
    topic = topic_for(inst, to)

    cond do
      pid = whereis(inst, topic) ->
        {:ok, pid}

      Process.whereis(Topics.name(inst)) == nil ->
        {:error, :no_supervisor}

      tries == 0 ->
        {:error, :not_started}

      true ->
        case DynamicSupervisor.start_child(Topics.name(inst), {TopicSup, {inst, topic}}) do
          {:ok, _} ->
            ensure(inst, {:topic, topic}, tries - 1)

          {:error, {:already_started, sup}} ->
            settle(sup)
            ensure(inst, {:topic, topic}, tries - 1)

          other ->
            {:error, other}
        end
    end
  end

  # a topic supervisor that is still starting (or restarting its edge) answers only once its children are up
  defp settle(sup) when is_pid(sup) do
    Supervisor.count_children(sup)
  catch
    :exit, _gone -> :ok
  end

  @doc "Call the topic edge of `to` (`GenServer.call`). Exits like `GenServer.call` when there is no edge."
  @spec call(atom | pid, term, term, timeout) :: term
  def call(server, to, msg, timeout \\ @call_ms), do: call_edge(server, to, msg, timeout, 5)

  defp call_edge(server, to, msg, timeout, tries) do
    case edge(server, to) do
      {:ok, pid} -> GenServer.call(pid, msg, timeout)
      {:error, why} -> exit({:noproc, {__MODULE__, :call, [server, why]}})
    end
  catch
    # the edge was just killed and its supervisor has not restarted it yet: look it up again
    # (the call never ran, and `ensure/3` waits on the supervisor)
    :exit, {:noproc, _} when tries > 0 ->
      call_edge(server, to, msg, timeout, tries - 1)
  end

  @doc """
  Cast to the topic edge of `to`; `:ok`. Dropped when the node is not running, and when `to` is a session id with no
  row: no topic is known for it, so no edge is started (it would be the edge of the topic "").
  """
  @spec cast(atom | pid, term, term) :: :ok
  def cast(server, {:sid, sid} = to, msg) do
    case inst(server) do
      nil -> :ok
      inst -> if row_topic(inst, sid), do: cast_edge(server, to, msg), else: :ok
    end
  end

  def cast(server, to, msg), do: cast_edge(server, to, msg)

  defp cast_edge(server, to, msg) do
    case edge(server, to) do
      {:ok, pid} -> GenServer.cast(pid, msg)
      _ -> :ok
    end
  end

  @doc "Wait until every started edge of `server` applied what it was sent before this call."
  @spec barrier(atom | pid, timeout) :: :ok
  def barrier(server, timeout \\ @call_ms) do
    for pid <- edges(inst(server)), do: catch_exit(fn -> TopicEdge.sync(pid, timeout) end)
    :ok
  end

  defp catch_exit(f) do
    f.()
  catch
    :exit, _ -> :ok
  end
end
