defmodule Polianka.Boot.RootSupervisionTest do
  use ExUnit.Case, async: false
  alias Polianka.Persist.Latest

  defp pid(name), do: Process.whereis(name)

  test "killing Persist.Latest.Index restarts only itself; coalesced writes still land" do
    idx = wait_new(Polianka.Persist.Latest.Index, nil)
    tasks = wait_new(Polianka.Tasks, nil)
    registry = pid(Polianka.Registry)
    topics = wait_new(Polianka.Edge.Topics, nil)
    Process.exit(idx, :kill)
    new = wait_new(Polianka.Persist.Latest.Index, idx)
    assert new != idx
    assert pid(Polianka.Tasks) == tasks and pid(Polianka.Registry) == registry and pid(Polianka.Edge.Topics) == topics

    dir = Path.join(System.tmp_dir!(), "latest_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    file = Path.join(dir, "s.json")
    w = Latest.new(file, :t)
    for i <- 1..5, do: Latest.put(w, ~s({"n":#{i}}))
    assert :ok = Latest.flush(w)
    assert File.read!(file) == ~s({"n":5})
    File.rm_rf!(dir)
  end

  test "the root tree keeps Registry first under rest_for_one with Aux after it" do
    kids = Supervisor.which_children(Polianka.Supervisor) |> Enum.reverse() |> Enum.map(&elem(&1, 0))
    assert hd(kids) == Polianka.Registry
    assert Polianka.Aux in kids
    assert Supervisor.count_children(Polianka.Aux).workers >= 1
  end

  defp wait_new(name, old, n \\ 100) do
    case pid(name) do
      p when is_pid(p) and p != old ->
        p

      _ when n > 0 ->
        Process.sleep(50)
        wait_new(name, old, n - 1)

      _ ->
        nil
    end
  end
end
