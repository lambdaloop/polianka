defmodule Polianka.Root.LedgerRefoldTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.Ledger

  defp entry(n, status) do
    %{"kind" => "entry", "id" => "L-#{n}", "type" => "fact", "status" => status, "text" => "entry number #{n}"}
  end

  test "B192: refolding past the cap keeps every live entry and drops settled ones first" do
    live = for n <- 1..6, do: entry(n, "active")
    old = for n <- 7..9, do: entry(n, "superseded")
    kept = Ledger.refold_lines(live ++ old, 4)
    ids = Enum.map(kept, & &1["id"])
    for n <- 1..6, do: assert("L-#{n}" in ids)
    refute Enum.any?(ids, &(&1 in ["L-7", "L-8", "L-9"]))
  end

  test "B192: with room left the newest settled entries are kept" do
    live = [entry(1, "active")]
    old = for n <- 2..5, do: entry(n, "superseded")
    ids = Ledger.refold_lines(live ++ old, 3) |> Enum.map(& &1["id"])
    assert "L-1" in ids and length(ids) == 3
  end

  test "B192: a policy entry without text and with an expiry renders" do
    e = %{
      "id" => "L-1",
      "type" => "policy",
      "status" => "active",
      "text" => nil,
      "fields" => %{"expires_at" => "2030-01-02T00:00:00Z"}
    }

    assert Ledger.line(e) =~ "until 2030-01-02"
  end
end
