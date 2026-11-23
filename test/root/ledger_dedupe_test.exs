defmodule Polianka.Root.LedgerDedupeTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.Ledger

  test "duplicate/near detection" do
    act = [%{"id" => "L-1", "type" => "fact", "status" => "active", "text" => "the build uses mix release"}]
    assert {:duplicate, "L-1"} = Ledger.duplicate_of(act, "fact", "The build uses mix release.")
    assert nil == Ledger.duplicate_of(act, "fact", "completely unrelated words here")
    assert nil == Ledger.duplicate_of(act, "policy", "the build uses mix release")
  end

  test "merge dedupes and hwm" do
    l = [%{"kind" => "entry", "id" => "L-3"}]
    m = Ledger.merge_lines(l, [%{"kind" => "entry", "id" => "L-3"}, %{"kind" => "entry", "id" => "L-7"}])
    assert length(m) == 2
    assert %{"topic_n" => 7} = Ledger.hwm(m)
  end
end
