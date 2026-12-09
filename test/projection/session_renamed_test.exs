defmodule Polianka.Projection.SessionRenamedTest do
  # session.renamed: the name changes, the old name stays reserved, a later snapshot keeps the new name, undo
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Projection.SessionNames

  defp ev(type, payload) do
    %{
      "id" => "e_" <> Integer.to_string(System.unique_integer([:positive])),
      "topic" => "t_1",
      "seq" => nil,
      "node" => "s_1",
      "gen" => 1,
      "ts" => "2026-11-10T00:00:00.000Z",
      "received_at" => "2026-11-10T00:00:00.000Z",
      "type" => type,
      "class" => nil,
      "takeaway" => nil,
      "origin" => "ext",
      "v" => 1,
      "payload" => payload
    }
  end

  defp base do
    Projection.new()
    |> Projection.apply(ev("topic.hello", %{"topic" => %{"id" => "t_1", "name" => "t"}, "gen" => 1}))
    |> Projection.apply(ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w"}}))
    |> Projection.apply(ev("session.spawned", %{"session" => %{"id" => "s_2", "topic" => "t_1", "name" => "x"}}))
  end

  defp rename(st, from, to, extra \\ %{}) do
    Projection.apply(
      st,
      ev(
        "session.renamed",
        Map.merge(%{"sid" => "s_1", "from" => from, "to" => to, "by" => "lili", "rid" => "rn_" <> to}, extra)
      )
    )
  end

  defp row(st, tbl, id) do
    k = if tbl == "session_names", do: "sid", else: "id"
    st |> Projection.rows(tbl) |> Enum.find(&(&1[k] == id))
  end

  test "a rename sets the name, keeps the old one and writes an audit line" do
    st = rename(base(), "w", "segmenter")
    assert row(st, "sessions", "s_1")["name"] == "segmenter"
    assert row(st, "sessions", "s_1")["renamed"]["from"] == "w"
    assert row(st, "session_names", "s_1")["old_names"] == ["w"]
    assert Enum.any?(Projection.rows(st, "audit_rows"), &(&1["takeaway"] == "renamed w to segmenter"))
  end

  test "a later snapshot with the spawn name does not revert the rename (restart mid-rename)" do
    st =
      base()
      |> rename("w", "segmenter")
      |> Projection.apply(ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w"}}))

    assert row(st, "sessions", "s_1")["name"] == "segmenter"
  end

  test "undo goes back to the old name and clears the renamed line" do
    st = base() |> rename("w", "segmenter") |> rename("segmenter", "w", %{"undo_of" => "rn_segmenter", "rid" => "rn_u"})
    assert row(st, "sessions", "s_1")["name"] == "w"
    assert row(st, "sessions", "s_1")["renamed"] == nil
    assert SessionNames.last(row(st, "session_names", "s_1")) == nil
  end

  test "names are checked: collision, old names reserved, reserved words, slug" do
    st = rename(base(), "w", "segmenter")
    sess = Projection.rows(st, "sessions")
    names = Projection.rows(st, "session_names")
    assert SessionNames.check(sess, names, "s_2", "segmenter") == {:error, {:name_taken, "s_1"}}
    assert SessionNames.check(sess, names, "s_2", "w") == {:error, {:name_taken, "s_1"}}
    assert SessionNames.check(sess, names, "s_1", "w") == {:ok, "w"}
    assert SessionNames.check(sess, names, "s_2", "manager") == {:error, :bad_name}
    assert SessionNames.check(sess, names, "s_2", "  ") == {:error, :empty_name}
    assert SessionNames.check(sess, names, "s_2", "x") == {:error, :unchanged}
    assert SessionNames.check(sess, names, "s_2", "Cell Counts!") == {:ok, "cell-counts"}
    assert is_binary(SessionNames.error_text({:name_taken, "s_1"}))
  end
end
