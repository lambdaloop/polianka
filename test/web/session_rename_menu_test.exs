defmodule PoliankaWeb.SessionRenameMenuTest do
  # the session menu's Rename session: inline form, a clear error keeps the form open, Undo rename after a rename
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.SessionMenu

  defmodule Stub do
    def rename_session(_nid, "taken"), do: {:error, "Another session in this topic has or had that name."}
    def rename_session(nid, name), do: {:ok, %{"sid" => nid, "to" => name}}
    def undo_session_rename(nid), do: {:ok, %{"sid" => nid}}
  end

  defp menu(node) do
    {:ok, m} = SessionMenu.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})
    {:ok, m} = SessionMenu.update(%{id: "sm", node: node, notify: self(), actions: Stub, show: true}, m)
    m
  end

  defp html(m), do: render_component(SessionMenu, Map.drop(m.assigns, [:__changed__, :myself, :flash]))

  @node %{"id" => "s_1", "name" => "kid", "status" => "idle", "topic" => "t1"}

  test "Rename session opens an inline form and saves" do
    m = menu(@node)
    assert html(m) =~ ~s(id="sm-srename")
    {:noreply, m} = SessionMenu.handle_event("rename", %{}, m)
    assert html(m) =~ ~s(aria-label="New session name")
    assert html(m) =~ ~s(value="kid")
    {:noreply, _} = SessionMenu.handle_event("srename_save", %{"name" => "Cell Counter"}, m)
    assert_receive {:control_done, :rename_session, "s_1"}
  end

  test "a taken name shows a clear error and keeps the form open" do
    {:noreply, m} = SessionMenu.handle_event("rename", %{}, menu(@node))
    {:noreply, m} = SessionMenu.handle_event("srename_save", %{"name" => "taken"}, m)
    h = html(m)
    assert h =~ "has or had that name"
    assert h =~ ~s(aria-label="New session name")
    refute_receive {:control_done, _, _}, 50
  end

  test "Undo rename shows after a rename and the manager row has no session rename" do
    m = menu(Map.put(@node, "renamed", %{"from" => "kid", "to" => "cell-counter"}))
    assert html(m) =~ "Undo rename"
    {:noreply, _} = SessionMenu.handle_event("srename_undo", %{}, m)
    assert_receive {:control_done, :undo_session_rename, "s_1"}
    refute html(menu(@node)) =~ "Undo rename"
  end
end
