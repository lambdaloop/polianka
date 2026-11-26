defmodule PoliankaWeb.ReportMigrateTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.ReportLive.Model

  defp r(id, at, claim, extra \\ %{}),
    do: Map.merge(%{"id" => id, "node" => "n1", "created_at" => at, "claim" => claim, "status" => "noted"}, extra)

  test "vN results link to the earlier v(N-1) result of the same session; a v2 with no v1 starts its own claim (hidra-3d)" do
    rs = [
      r("a", "2026-11-10T16:42", "k=6 KMeans gives four clusters"),
      r("b", "2026-11-10T16:51", "v2 cluster videos: crop follows the mouse"),
      r("c", "2026-11-10T16:57", "v3 cluster videos use above-floor cameras"),
      r("x", "2026-11-10T16:58", "v2 of something", %{"node" => "n2"})
    ]

    out = Model.infer_chains(rs) |> Map.new(&{&1["id"], &1})
    assert out["b"]["supersedes"] == nil
    assert out["c"]["supersedes"] == "b"
    assert out["c"]["detail"]["reason"] == "migrated (v3 in text)"
    assert out["x"]["supersedes"] == nil
    assert out["a"]["supersedes"] == nil
    assert Enum.map(Model.infer_chains(rs), & &1["id"]) == ~w(a b c x)
  end

  test "explicit links and non-vN claims are left alone" do
    rs = [r("a", "1", "first"), r("b", "2", "v2 next", %{"supersedes" => "z"}), r("c", "3", "version two")]
    out = Model.infer_chains(rs) |> Map.new(&{&1["id"], &1})
    assert out["b"]["supersedes"] == "z"
    assert out["c"]["supersedes"] == nil
  end

  test "a v1/v2/v3 run shows as one claim with three versions; an unrelated earlier finding stays its own claim" do
    rs = [r("k", "0", "k=6 clusters"), r("a", "1", "v1 base"), r("b", "2", "v2 more"), r("c", "3", "v3 most")]
    items = Model.chat_items([], rs, [], all: true)
    cls = for %{cl: cl} <- items, do: cl

    assert [
             %{v: 3, versions: [_, %{kind: "revised"}, %{reason: "migrated (v3 in text)"}]},
             %{v: 1, title: "k=6 clusters"}
           ] = Enum.sort_by(cls, & &1.v, :desc)
  end
end
