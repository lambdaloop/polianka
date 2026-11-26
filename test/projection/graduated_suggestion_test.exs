defmodule Polianka.Projection.GraduatedSuggestionTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Projection.Db

  defp ev(n, sug, prev) do
    %{
      "id" => "ev#{n}",
      "type" => "proposal.created",
      "topic" => "t1",
      "node" => "s1",
      "rowid" => n,
      "ts" => "2026-11-23T20:1#{n}:00Z",
      "received_at" => "2026-11-23T20:1#{n}:00Z",
      "takeaway" => "build suggestion #{sug}",
      "payload" => %{
        "proposal" => sug,
        "kind" => "build_suggestion",
        "body" => %{"title" => sug, "graduated_from" => prev}
      }
    }
  end

  test "a build suggestion filed as a successor closes its predecessor (chain of three leaves one open)" do
    st =
      Enum.reduce(
        [ev(1, "pr_a", nil), ev(2, "pr_b", "pr_a"), ev(3, "pr_c", "pr_b")],
        Projection.new(),
        &Projection.apply(&2, &1)
      )

    assert %{"state" => "resolved", "outcome" => "superseded", "target" => "pr_b"} = Db.get(st, "proposals", "pr_a")
    assert %{"state" => "resolved", "outcome" => "superseded", "target" => "pr_c"} = Db.get(st, "proposals", "pr_b")
    assert %{"state" => "open"} = Db.get(st, "proposals", "pr_c")
  end
end
