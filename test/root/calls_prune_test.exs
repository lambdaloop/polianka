defmodule Polianka.Root.Server.CallsPruneTest do
  use ExUnit.Case, async: true

  alias Polianka.Root.Server.Calls
  alias Polianka.Root.Text

  test "B129 the run records keep the newest sessions up to the cap" do
    runs = Map.new(1..10, &{"s#{&1}", {&1 * 1000, false}})
    kept = Calls.prune_runs(runs, 4)
    assert map_size(kept) == 4
    assert Map.keys(kept) |> Enum.sort() == ["s10", "s7", "s8", "s9"]
    assert Calls.prune_runs(runs, 50) == runs
  end

  test "B129 re-surfaced proposal keys older than the ttl are forgotten" do
    now = 100 * 86_400_000
    old = Text.iso(now - 40 * 86_400_000)
    fresh = Text.iso(now - 86_400_000)
    seen = %{"proposal:a" => old, "proposal:b" => fresh, "proposal:c" => "not a time"}
    assert Calls.prune_surfaced(seen, now) == %{"proposal:b" => fresh, "proposal:c" => "not a time"}
  end
end
