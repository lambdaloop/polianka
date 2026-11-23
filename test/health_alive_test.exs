defmodule Polianka.Health.AliveTest do
  use ExUnit.Case, async: false
  alias Polianka.Health.Alive

  @tag :tmp_dir
  test "a stale last_alive at boot gives the downtime and a warning; the file is refreshed", %{tmp_dir: dir} do
    now = System.os_time(:second)
    File.write!(Path.join(dir, "last_alive"), Integer.to_string(now - 600))
    {:ok, pid} = Alive.start_link(dir: dir, name: nil, every: 50)
    assert %{"seconds" => s} = Alive.downtime()
    assert s in 600..610
    assert [%{warning: "Polianka was down for 10 min" <> _}] = Alive.warnings()
    Process.sleep(120)
    assert String.to_integer(File.read!(Path.join(dir, "last_alive"))) >= now
    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "no file: no downtime, no warning", %{tmp_dir: dir} do
    {:ok, pid} = Alive.start_link(dir: dir, name: nil)
    assert Alive.downtime() == nil
    assert Alive.warnings() == []
    assert File.exists?(Path.join(dir, "last_alive"))
    GenServer.stop(pid)
  end
end
