defmodule PoliankaWeb.P3ReviewFixesTest do
  use ExUnit.Case, async: false

  alias PoliankaWeb.{Read, Sidebar}

  test "sidebar coalesces topics_changed into one reload and only continues to views with handle_info" do
    s = %Phoenix.LiveView.Socket{view: PoliankaWeb.HomeLive, assigns: %{__changed__: %{}}}
    assert {:halt, s} = Sidebar.side_refresh({:topics_changed}, s)
    assert s.assigns.side_reload_pending
    assert {:halt, ^s} = Sidebar.side_refresh({:topics_changed}, s)
    # one reload per window (about 1 s): wait the window plus slack
    assert_receive :side_reload, 2_500
    refute_receive :side_reload, 1_200
    assert {:cont, s2} = Sidebar.side_refresh(:side_reload, s)
    refute s2.assigns.side_reload_pending
    assert is_list(s2.assigns.side)
  end

  describe "sidebar reload on table folds" do
    defp socket, do: %Phoenix.LiveView.Socket{view: PoliankaWeb.HomeLive, assigns: %{__changed__: %{}}}

    test "a fold of a table the model reads schedules one reload, however many arrive" do
      for tables <- [["sessions"], ["watches", "inbox_items"], ["reports"], :all] do
        assert {:halt, s} = Sidebar.side_refresh({:table_folded, "t1", 7, tables, :many}, socket())
        assert s.assigns.side_reload_pending
        assert {:halt, ^s} = Sidebar.side_refresh({:table_folded, "t2", 8, tables, :many}, s)
        assert_receive :side_reload, 2_500
      end
    end

    test "a fold that only touches tables the model does not read changes nothing" do
      s = socket()
      assert {:halt, ^s} = Sidebar.side_refresh({:table_folded, "t1", 7, ["inbox_items", "commands"], :many}, s)
      refute_receive :side_reload, 700
    end

    test "reload_on?/1 lists every table the model reads" do
      for t <- ~w(topics sessions watches subagents reports results posts asks intents),
          do: assert(Sidebar.reload_on?([t]))

      refute Sidebar.reload_on?(["inbox_items"])
    end
  end

  test "node -> topic cache lives in ETS" do
    Read.init_cache()
    Read.remember_node("n_cache_test", "t_cache_test")
    assert :ets.lookup(:polianka_web_node_topic, "n_cache_test") == [{"n_cache_test", "t_cache_test"}]
    assert {:ok, "t_cache_test"} = Read.topic_of("n_cache_test")
  end
end
