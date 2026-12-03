defmodule Polianka.Projection.PortableTest do
  use ExUnit.Case, async: true

  alias Polianka.Projection
  alias Polianka.Projection.Portable

  @root Path.expand("../../lib/polianka", __DIR__)

  defp dump(rowid, extra \\ %{}) do
    %{
      "ledger" => [
        Map.merge(
          %{"event_rowid" => rowid, "topic" => "t1", "kind" => "claim", "nested" => %{"_rowid" => rowid, "x" => 1}},
          extra
        )
      ],
      "posts" => [%{"id" => "a", "text" => "hi"}]
    }
  end

  test "rowid fields do not change the hash, other fields do" do
    assert Portable.hash(dump(1)) == Portable.hash(dump(900))
    refute Portable.hash(dump(1)) == Portable.hash(dump(1, %{"kind" => "other"}))
    refute Portable.hash(dump(1)) == Portable.hash(Map.put(dump(1), "posts", []))
  end

  test "strip removes the fields at any depth and keeps the rest" do
    stripped = Portable.strip(dump(5))
    assert [%{"nested" => nested} = row] = stripped["ledger"]
    refute Map.has_key?(row, "event_rowid")
    assert nested == %{"x" => 1}
    assert stripped["posts"] == [%{"id" => "a", "text" => "hi"}]
  end

  test "hash is hex sha256 and stable for an empty replay" do
    h = Projection.new() |> Projection.dump() |> Portable.hash()
    assert h =~ ~r/^[0-9a-f]{64}$/
    assert h == Projection.new() |> Projection.dump() |> Portable.hash()
  end

  test "an event folded under two different rowids gives the same portable hash" do
    ev = fn rowid ->
      %{
        "rowid" => rowid,
        "id" => "e1",
        "topic" => "t1",
        "seq" => 1,
        "node" => "n1",
        "ts" => 1,
        "type" => "note.posted",
        "payload" => %{"text" => "hello"}
      }
    end

    a = Projection.new() |> Projection.apply(ev.(7)) |> Projection.dump()
    b = Projection.new() |> Projection.apply(ev.(7000)) |> Projection.dump()
    assert Portable.hash(a) == Portable.hash(b)
  end

  test "every rowid-named key in lib/polianka/projection is covered by rowid_fields (plus the event's own rowid)" do
    allowed = Portable.rowid_fields() ++ ["rowid"]
    assert rowid_keys(@root) -- allowed == []
  end

  test "the scan fails on a new rowid-named key (mutation check)" do
    assert rowid_keys_in(~s|%{"item_rowid" => 1, "event_rowid" => 2}|) -- (Portable.rowid_fields() ++ ["rowid"]) == [
             "item_rowid"
           ]
  end

  defp rowid_keys(root) do
    files = Path.wildcard(Path.join(root, "projection/*.ex")) ++ [Path.join(root, "projection.ex")]
    files |> Enum.flat_map(&(&1 |> File.read!() |> rowid_keys_in())) |> Enum.uniq()
  end

  defp rowid_keys_in(src) do
    ~r/"([A-Za-z_]*rowid[A-Za-z_]*)"/ |> Regex.scan(src) |> Enum.map(&List.last/1) |> Enum.uniq()
  end
end
