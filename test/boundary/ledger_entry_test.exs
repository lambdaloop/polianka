defmodule Polianka.Boundary.LedgerEntryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Polianka.Boundary.LedgerEntry

  test "a full entry keeps raw values and normalizes the three maps and the status" do
    raw = %{
      "id" => "l1",
      "type" => "fact",
      "text" => "t",
      "by" => %{"kind" => "human"},
      "status" => "weird",
      "tags" => ["a"],
      "extra" => 1
    }

    assert {:ok,
            %LedgerEntry{
              id: "l1",
              type: "fact",
              by: %{"kind" => "human"},
              source: %{},
              fields: %{},
              status: "active",
              tags: ["a"]
            }} = LedgerEntry.parse(raw)

    assert {:ok, %LedgerEntry{status: "proposed"}} = LedgerEntry.parse(%{"id" => "l2", "status" => "proposed"})
  end

  test "no id is skipped without a parse error, a non-map by or a non-map entry is refused" do
    assert :skip = LedgerEntry.parse(nil)
    assert :skip = LedgerEntry.parse(%{"text" => "x"})
    assert :skip = LedgerEntry.parse(%{"id" => ""})
    assert {:error, {:not_a_map, "by"}} = LedgerEntry.parse(%{"id" => "l", "by" => "human"})
    assert {:error, :not_a_map} = LedgerEntry.parse("junk")
  end

  property "never raises on any term and never yields a struct without an id" do
    check all(t <- StreamData.term()) do
      case LedgerEntry.parse(t) do
        {:ok, %LedgerEntry{id: id}} -> assert id not in [nil, "", false, 0]
        other -> assert other == :skip or match?({:error, _}, other)
      end
    end
  end
end
