defmodule Polianka.Root.AuditRoutingTest do
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime
  alias Polianka.Root.{AskRouting, Audit}

  setup do
    on_exit(fn -> Polianka.Config.delete_test(:test_audit_mover) end)
  end

  test "Move to a worktree on a stored audit card (gate only, no audit key) runs the move hook" do
    me = self()

    Polianka.Config.put_test(:test_audit_mover, fn repo, patch, owner ->
      send(me, {:move, repo, patch, owner})
      {:ok, "audit-x"}
    end)

    card = Audit.card(["lib/a.ex"], ["s_child"], "dev/guards/p.patch", ["s_child"])
    # the asks projection drops the payload "audit" key; the hub routes on what was stored
    stored = card |> Map.delete("audit") |> Map.merge(%{"id" => "q1", "session" => "s_child"})
    extra = fn kind, ask, ans -> Runtime.root_extra("t", "/repo", kind, ask, ans) end
    ctx = %{root_sid: "s_root", children: %{"s_child" => %{"restart_pending" => true}}, extra: extra}

    assert {:child, "s_child", text} = AskRouting.route(stored, "Move to a worktree", %{"option" => "worktree"}, ctx)
    assert_received {:move, "/repo", "dev/guards/p.patch", "s_child"}
    assert text =~ "moved to worktree audit-x"
  end

  test "keep on a stored audit card does not move" do
    Polianka.Config.put_test(:test_audit_mover, fn _, _, _ -> flunk("moved") end)
    stored = Audit.card(["a"], [], "p") |> Map.delete("audit") |> Map.merge(%{"id" => "q1", "session" => "s_root"})
    extra = fn kind, ask, ans -> Runtime.root_extra("t", "/repo", kind, ask, ans) end

    assert {:manager, "ok", _} =
             AskRouting.route(stored, "ok", %{"option" => "keep"}, %{root_sid: "s_root", extra: extra})
  end
end
