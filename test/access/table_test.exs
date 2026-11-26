defmodule Polianka.Access.TableTest do
  use ExUnit.Case, async: true
  alias Polianka.Access.Table

  test "roots, grants and the delegation are rows of one table" do
    now = ~U[2026-11-24 12:00:00Z]

    settings = %{
      "project_roots" => [
        %{"path" => "/groups/a/b/c/repo", "by" => "human", "at" => "t1"},
        %{"path" => "/x/y/z/w", "by" => "auto"}
      ],
      "delegation" => %{"classes" => ["access", "upload"], "until" => "2026-11-25T00:00:00Z"}
    }

    grants = [
      %{
        "policy_id" => "p1",
        "state" => "open",
        "d12_class" => "jobs",
        "scope" => %{"pattern" => "login2: bsub bjobs"},
        "created_at" => "2026-11-24T10:00:00Z",
        "created_by" => "human"
      },
      %{"policy_id" => "p2", "state" => "revoked", "d12_class" => "jobs", "scope" => %{}},
      %{
        "policy_id" => "p3",
        "state" => "open",
        "d12_class" => "topic_action",
        "scope" => %{"actions" => ["*"]},
        "created_at" => "2026-11-24T11:00:00Z"
      }
    ]

    rows = Table.rows(settings, grants, now)
    assert Enum.map(rows, & &1.kind) == [:root, :grant, :grant, :delegation]
    assert [%{what: "/groups/a/b/c/repo/**", revoke: "/groups/a/b/c/repo"} | _] = rows
    assert Enum.find(rows, &(&1.revoke == "p1")).what == "login2: bsub bjobs"
    assert Enum.find(rows, &(&1.revoke == "p3")).what == "any action without a tap"
    assert Enum.all?(rows, &(&1.kind == :delegation or &1.until == nil)), "grants never expire"
    refute Enum.any?(rows, &(&1.revoke == "p2")), "revoked grants are not rows"
  end

  test "an expired delegation is no row" do
    assert Table.rows(
             %{"delegation" => %{"classes" => [], "until" => "2026-01-01T00:00:00Z"}},
             [],
             ~U[2026-11-24 12:00:00Z]
           ) == []
  end
end
