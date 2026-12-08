defmodule PoliankaWeb.SidebarFillTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.Sidebar.Fill

  defp socket(connected?), do: %Phoenix.LiveView.Socket{transport_pid: if(connected?, do: self(), else: nil)}

  defp table do
    :ets.new(:sidebar_fill_test, [:set, :public])
  end

  defp copy(t, at), do: :ets.insert(t, {:side, at, :val})

  defp fill_fn(t) do
    me = self()

    fn ->
      send(me, :filled)
      copy(t, System.monotonic_time(:millisecond))
    end
  end

  defp load_fn(me), do: fn s -> send(me, :loaded) && s end

  test "a fresh copy is read into the page without a fill" do
    t = table()
    copy(t, System.monotonic_time(:millisecond))
    s = socket(true)
    assert Fill.refresh(s, t, 60_000, fill_fn(t), load_fn(self())) == s
    assert_received :loaded
    refute_received :filled
  end

  test "a stale copy on a connected page starts a refill and keeps the page's copy" do
    t = table()
    copy(t, System.monotonic_time(:millisecond) - 120_000)
    s = socket(true)
    assert Fill.refresh(s, t, 1_000, fill_fn(t), load_fn(self())) == s
    refute_received :loaded
    assert_receive :filled, 1_000
    assert_receive :side_reload, 1_000
  end

  test "a page that is not connected reads the copy at once" do
    t = table()
    copy(t, System.monotonic_time(:millisecond) - 120_000)
    Fill.refresh(socket(false), t, 1_000, fill_fn(t), load_fn(self()))
    assert_received :loaded
    refute_received :filled
  end

  test "a missing cache table reads the page at once" do
    Fill.refresh(socket(true), :sidebar_fill_no_such_table, 1_000, fn -> :ok end, load_fn(self()))
    assert_received :loaded
  end

  test "a fresh fill lock stops a second fill from starting" do
    t = table()
    now = System.monotonic_time(:millisecond)
    copy(t, now - 120_000)
    :ets.insert(t, {:side_fill, now})
    Fill.refresh(socket(true), t, 1_000, fill_fn(t), load_fn(self()))
    assert [{:side_fill, ^now}] = :ets.lookup(t, :side_fill)
    refute_received :filled
  end
end
