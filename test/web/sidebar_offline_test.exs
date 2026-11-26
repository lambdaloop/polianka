defmodule PoliankaWeb.SidebarOfflineTest do
  # registers a fake topic server under the global Polianka.Registry
  use ExUnit.Case, async: false
  alias PoliankaWeb.Sidebar

  defp fake_topic(tid, info) do
    me = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(Polianka.Registry, {:topic, tid}, nil)
        send(me, :registered)
        loop(info)
      end)

    assert_receive :registered
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp loop(info) do
    receive do
      {:"$gen_call", from, :info} ->
        GenServer.reply(from, {:ok, info})
        loop(info)

      _ ->
        loop(info)
    end
  end

  test "a live topic server overrides a stale online=0 row: running sessions are not paused" do
    tid = "tp_side_#{System.unique_integer([:positive])}"
    fake_topic(tid, %{connected: false, online: true})
    refute Sidebar.topic_offline?(tid, %{"online" => 0})

    assert Sidebar.disp(%{"status" => "working", "_offline" => Sidebar.topic_offline?(tid, %{"online" => 0})}) ==
             "working"
  end

  test "a topic server without a root or edge is offline even if the row says online" do
    tid = "tp_side_#{System.unique_integer([:positive])}"
    fake_topic(tid, %{connected: false, online: false})
    assert Sidebar.topic_offline?(tid, %{"online" => 1})
  end

  test "no topic server: the row decides" do
    tid = "tp_side_none_#{System.unique_integer([:positive])}"
    assert Sidebar.topic_offline?(tid, %{"online" => 0})
    refute Sidebar.topic_offline?(tid, %{"online" => 1})
  end
end
