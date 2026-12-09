defmodule Polianka.Tools.Hub.SessionRenameTest do
  # hub_session{op: rename | undo_rename}: manager only, slug + unique names, old name still reaches the session
  use ExUnit.Case, async: false
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.Projection.Db
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_rename"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    ToolHost.topic(@topic, @root, name: "names", folder: "/w")
    %{h: @topic}
  end

  defp call(h, n, tool, args, from), do: ToolHost.call(h, n, tool, args, from, %{})
  defp text(r), do: r["text"] || get_in(r, ["result", "text"]) || inspect(r)

  defp child(h, n, name) do
    assert call(h, n, "hub_spawn", %{"task" => "x", "name" => name}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    "s_" <> String.downcase(ToolHost.req(n))
  end

  defp name(h, sid), do: Db.get(ToolHost.projection(h), "sessions", sid)["name"]

  test "the manager renames a session, the old name still reaches it, and undo restores it", %{h: h} do
    kid = child(h, 1, "kid")
    r = call(h, 2, "hub_session", %{"op" => "rename", "name" => "kid", "new_name" => "Cell Counter"}, @root)
    assert r["ok"], inspect(r)
    assert text(r) =~ "cell-counter"
    assert name(h, kid) == "cell-counter"

    # the old name resolves (a message in flight still reaches it)
    r = call(h, 3, "hub_send", %{"to" => "kid", "text" => "hi"}, @root)
    assert r["ok"], inspect(r)

    r = call(h, 4, "hub_session", %{"op" => "undo_rename", "name" => "cell-counter"}, @root)
    assert r["ok"], inspect(r)
    assert name(h, kid) == "kid"
  end

  test "a taken name, the manager's own row and a non-manager caller are refused", %{h: h} do
    kid = child(h, 1, "kid")
    _ = child(h, 2, "other")
    r = call(h, 3, "hub_session", %{"op" => "rename", "name" => "kid", "new_name" => "other"}, @root)
    refute r["ok"]
    assert text(r) =~ "has or had that name"
    assert name(h, kid) == "kid"

    r = call(h, 4, "hub_session", %{"op" => "rename", "name" => "kid", "new_name" => "manager"}, @root)
    refute r["ok"]

    r = call(h, 5, "hub_session", %{"op" => "rename", "name" => "kid", "new_name" => "mine"}, kid)
    refute r["ok"]
    assert text(r) =~ "manager only"

    r = call(h, 6, "hub_session", %{"op" => "undo_rename", "name" => "kid"}, @root)
    refute r["ok"]
    assert text(r) =~ "No rename to undo"
  end
end
