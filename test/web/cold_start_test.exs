defmodule PoliankaWeb.ColdStartTest do
  # A restart must never show "no topics": the last complete sidebar model is persisted and
  # served at boot, topics a cold load misses keep their last copy, and the home page says it
  # is starting while the warm-up runs.
  use ExUnit.Case, async: false

  alias PoliankaWeb.Sidebar

  setup do
    PoliankaWeb.Read.init_cache()
    Sidebar.invalidate()
    on_exit(fn -> Sidebar.invalidate() end)
    :ok
  end

  defp topic(id, newest), do: %{id: id, key: "t:#{id}", kind: "topic", name: id, newest: newest, kids: [], running: []}

  test "a persisted model is restored at boot as a stale, incomplete copy" do
    dir = Path.join(System.tmp_dir!(), "pe-cold-#{System.unique_integer([:positive])}")
    path = Path.join(dir, "sidebar.etf")
    File.mkdir_p!(dir)
    File.write!(path, :erlang.term_to_binary(%{v: 1, side: [topic("t1", "b"), topic("t2", "a")]}))

    assert {:ok, 2} = Sidebar.restore(path)
    [{:side, _at, {side, complete}}] = :ets.lookup(:polianka_web_page_cache, :side)
    assert complete == false
    assert Enum.map(side, & &1.id) == ["t1", "t2"]
    assert Enum.all?(side, & &1.stale)
    File.rm_rf!(dir)
  end

  test "a missing or corrupt file restores nothing" do
    assert Sidebar.restore("/nonexistent/sidebar.etf") == :none
    p = Path.join(System.tmp_dir!(), "pe-cold-bad-#{System.unique_integer([:positive])}")
    File.write!(p, "garbage")
    assert Sidebar.restore(p) == :none
    File.rm!(p)
  end

  test "an incomplete load keeps the last copy of the topics it missed" do
    prev = {0, {[topic("t1", "b"), topic("t2", "a")], true}}
    {side, false} = Sidebar.keep_unloaded({[topic("t2", "c")], false}, prev)
    assert Enum.map(side, & &1.id) == ["t2", "t1"]
    assert Enum.find(side, &(&1.id == "t1")).stale
    refute Map.get(Enum.find(side, &(&1.id == "t2")), :stale)
    # complete loads replace the copy as they are
    assert Sidebar.keep_unloaded({[topic("t3", "x")], true}, prev) == {[topic("t3", "x")], true}
  end

  test "the home page says it is starting, not 'no topics', while topics warm up" do
    key = {Polianka.Topic.Warmer, :state}
    old = :persistent_term.get(key, nil)
    on_exit(fn -> if old, do: :persistent_term.put(key, old), else: :persistent_term.erase(key) end)

    :persistent_term.put(key, %{started: 1, done: 3, total: 13, finished_at: nil})
    assert PoliankaWeb.HomeLive.starting([]) == "3/13"
    :persistent_term.put(key, %{started: 1, done: 0, total: nil, finished_at: nil})
    assert PoliankaWeb.HomeLive.starting([]) == true
    assert PoliankaWeb.HomeLive.starting([topic("t1", "a")]) == false
    :persistent_term.put(key, %{started: 1, done: 13, total: 13, finished_at: 2})
    assert PoliankaWeb.HomeLive.starting([]) in [true, false]
  end
end
