defmodule Polianka.TopicLink.HealthTest do
  use ExUnit.Case, async: false
  alias Polianka.TopicLink.{Health, Hub}

  setup do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"health_hub_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Hub, [name: name]})
    {:ok, hub: name, pid: pid}
  end

  defp put(pid, f), do: :sys.replace_state(pid, f)

  test "a parked link shows in the report, the warnings and the topic note", %{hub: hub, pid: pid} do
    put(pid, fn st ->
      %{
        st
        | down: %{"t1" => %{home: "ws1", since: 1}, "t2" => %{home: "ws1", since: 1}},
          refused: %{"t1" => %{reason: "unsupported", text: "events refused: seq_conflict", at: 5}}
      }
    end)

    assert %{down: 2, refused: [%{topic: "t1", reason: "unsupported"}], healed: []} = Health.report(hub)
    assert [%{topic: "t1", warning: "topic link parked" <> _}] = Health.warnings(hub)
    assert {:parked, "Topic link parked" <> _} = Health.note("t1", hub)
    assert Health.note("t2", hub) == nil
  end

  test "a repaired copy shows as healed, an unknown topic or a dead hub says nothing", %{hub: hub, pid: pid} do
    put(pid, fn st ->
      %{
        st
        | down: %{"t1" => %{home: "ws1", since: 1}},
          healed: %{"t1" => %{at: 5, from_seq: 846_356, moved: 3, position: 9}}
      }
    end)

    assert {:healed, text} = Health.note("t1", hub)
    assert text =~ "846356" and text =~ "3 hub-written"
    assert Health.warnings(hub) == []
    assert Health.note("nope", hub) == nil
    assert Health.note("t1", :no_such_hub) == nil
  end
end
