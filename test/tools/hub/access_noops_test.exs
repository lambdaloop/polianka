defmodule Polianka.Tools.Hub.AccessNoopsTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub.AccessNoops

  test "B176: a marker written by a short-lived process is still seen afterwards" do
    key = {"t_noop", "s_noop", System.unique_integer([:positive])}
    refute AccessNoops.seen?(key)
    {pid, ref} = spawn_monitor(fn -> AccessNoops.mark(key) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert AccessNoops.seen?(key)
  end
end
