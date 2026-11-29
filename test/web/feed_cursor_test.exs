defmodule PoliankaWeb.FeedCursorTest do
  @moduledoc "B212: the topic feed cursor names the boundary post by created_at and rowid."
  use ExUnit.Case, async: true
  alias PoliankaWeb.Read.Nodes

  defp post(rowid, at), do: %{"created_at" => at, "event_rowid" => rowid}

  test "posts sharing the boundary created_at are neither repeated nor skipped" do
    posts = [post(1, "t1"), post(2, "t2"), post(3, "t2"), post(4, "t2"), post(5, "t3")]
    sorted = Enum.sort_by(posts, &{&1["created_at"], &1["event_rowid"]}, :desc)
    # first page = the 2 newest: rowid 5 and 4
    [_, boundary] = Enum.take(sorted, 2)
    cursor = Nodes.cursor_of(boundary)
    assert cursor == "t2#4"
    rest = Enum.filter(sorted, &Nodes.before_cursor?(&1, cursor))
    assert Enum.map(rest, & &1["event_rowid"]) == [3, 2, 1]
  end

  test "a bare created_at cursor still means strictly older, and nil means everything" do
    posts = [post(1, "t1"), post(2, "t2"), post(3, "t2")]
    assert Enum.map(Enum.filter(posts, &Nodes.before_cursor?(&1, "t2")), & &1["event_rowid"]) == [1]
    assert Enum.all?(posts, &Nodes.before_cursor?(&1, nil))
    assert Nodes.before_cursor?(post(1, "t1"), "t2#x")
  end
end
