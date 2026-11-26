defmodule Polianka.Edge.SweepScopeTest do
  @moduledoc """
  Every topic edge runs the periodic sweeps of its own state. A sweep over the whole session table would make N edges
  probe (and relaunch) every manager N times per tick: an edge sweeps its topic's sessions only, the node's base state
  (no topic) sweeps all of them.
  """
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime.{Mirror, Roots}

  defmodule Session do
    @moduledoc false
    def info(id) do
      send(:sweep_scope_test, {:probed, id})
      %{status: :idle}
    end
  end

  setup do
    Process.register(self(), :sweep_scope_test)
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    tab = :ets.new(:sweep_scope, [:set, :public])

    for t <- ["ta", "tb", "tc"], role <- ["manager", "worker"] do
      id = "#{role}-#{t}"
      :ets.insert(tab, {id, %{"id" => id, "role" => role, "status" => "live", "topic" => t}})
    end

    {:ok, tab: tab}
  end

  defp edge(tab, topic), do: %{stab: tab, topic: topic, root_probing: nil, o: %{session: Session}}
  defp probed(acc \\ []), do: receive(do: ({:probed, id} -> probed([id | acc])), after: (300 -> Enum.sort(acc)))

  test "scope is the edge's topic, or every session on the node's base state", %{tab: tab} do
    assert tab |> edge("ta") |> Mirror.scope() |> Map.keys() |> Enum.sort() == ["manager-ta", "worker-ta"]
    assert tab |> edge(nil) |> Map.delete(:topic) |> Mirror.scope() |> map_size() == 6
  end

  test "root_watch of each topic edge probes its own manager once and no other topic's", %{tab: tab} do
    for t <- ["ta", "tb", "tc"] do
      st = Roots.root_watch(edge(tab, t))
      assert is_integer(st.root_probing)
      assert probed() == ["manager-#{t}"]
    end
  end

  test "the node base state probes every manager once", %{tab: tab} do
    Roots.root_watch(tab |> edge(nil) |> Map.delete(:topic))
    assert probed() == ["manager-ta", "manager-tb", "manager-tc"]
  end

  test "a root look for another topic's manager is not applied by this edge", %{tab: tab} do
    st = edge(tab, "ta")
    assert Roots.apply_root_looks(st, [{"manager-tb", :gone}]).root_probing == nil
    refute Map.has_key?(Roots.apply_root_looks(st, [{"manager-tb", :gone}]), :root_down)
  end
end
