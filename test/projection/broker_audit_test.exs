defmodule Polianka.Projection.BrokerAuditTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection

  defp ev(type, payload, rowid),
    do: %{
      "type" => type,
      "node" => "s1",
      "topic" => "t1",
      "ts" => "2026-12-02T10:00:00Z",
      "rowid" => rowid,
      "payload" => payload
    }

  defp rows(events) do
    st = Enum.reduce(events, Projection.new(), &Projection.apply(&2, &1))
    Projection.rows(st, "audit_rows")
  end

  test "broker.ran becomes a read-only audit row with class, path, size, asker, approver, reason and exit" do
    ran =
      ev(
        "broker.ran",
        %{
          "id" => "b1",
          "class" => "data_delete",
          "asker" => "sess-a",
          "approver" => "auto: regenerable",
          "reason" => "clean build",
          "exit" => 0,
          "paths" => ["/w/proj/node_modules"],
          "argv" => ["rm", "-rf", "--", "/w/proj/node_modules"],
          "bytes" => 2048,
          "files" => 3
        },
        1
      )

    assert [row] = rows([ran])
    assert row["kind"] == "broker:data_delete"
    assert row["actor"] == "auto: regenerable"
    assert row["takeaway"] =~ "/w/proj/node_modules"
    assert row["takeaway"] =~ "2.0 KB, 3 files"
    assert row["takeaway"] =~ "exit 0"
    assert row["why"] =~ "asker sess-a"
    assert row["why"] =~ "approver auto: regenerable"
    assert row["why"] =~ "why: clean build"
    assert row["undo"] == nil
  end

  test "a run that did not start reads 'not run', and an argv stands in for paths" do
    ran =
      ev(
        "broker.ran",
        %{
          "class" => "publish",
          "asker" => "a",
          "approver" => "manager",
          "argv" => ["git", "push", "origin", "main"],
          "exit" => nil
        },
        2
      )

    assert [row] = rows([ran])
    assert row["takeaway"] =~ "git push origin main"
    assert row["takeaway"] =~ "not run"
  end

  test "a broker decision row carries the safeguard record" do
    d =
      ev(
        "approval.delegated",
        %{
          "kind" => "broker_safeguard",
          "broker" => "b1",
          "actor" => "manager",
          "summary" => "ran: git push --force origin main",
          "safeguard" => %{"backups" => [%{"branch" => "main", "ref" => "refs/polianka-backup/x/main"}]}
        },
        3
      )

    assert [row] = rows([d])
    assert row["kind"] == "broker_decision"
    assert row["actor"] == "manager"
    assert row["takeaway"] == "ran: git push --force origin main"
    assert row["why"] =~ "refs/polianka-backup/x/main"
  end

  test "other approval.delegated events add no broker row" do
    other = ev("approval.delegated", %{"ask" => "nope", "option" => "once", "actor" => "manager"}, 4)
    assert [] = Enum.filter(rows([other]), &String.starts_with?(&1["kind"], "broker"))
  end
end
