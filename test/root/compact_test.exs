defmodule Polianka.Root.CompactTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.Compact

  test "R15: compacts a settled session over the limit, not when busy/off, and backs off after a weak compaction" do
    assert Compact.limit(nil) == 150_000
    assert Compact.limit(%{"compact_at_tokens" => 0}) == 0
    assert Compact.limit(%{"compact_at_tokens" => "90000"}) == 90_000
    assert {:skip, _} = Compact.decide(100_000, 150_000)
    assert {:compact, %{"busy" => true} = s} = Compact.decide(160_000, 150_000)
    assert {:skip, ^s} = Compact.decide(200_000, 150_000, s)
    assert {:skip, _} = Compact.decide(200_000, 0)
    assert {:skip, _} = Compact.decide(200_000, 150_000, %{}, false)
    s = Compact.done(s, 140_000)
    # 140k after: not again until 140k + 37.5k
    assert {:skip, _} = Compact.decide(170_000, 150_000, s)
    assert {:compact, _} = Compact.decide(180_000, 150_000, s)
  end
end
