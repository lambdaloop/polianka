defmodule PoliankaWeb.PagesATest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Read.PagesA, as: R
  @endpoint PoliankaWeb.Endpoint

  defmodule FakeRead do
    def table("t1", "audit_rows"),
      do:
        {:ok,
         [
           %{
             "event_rowid" => 5,
             "topic" => "t1",
             "node" => "n1",
             "ts" => "2026-01-01T00:00:00Z",
             "kind" => "commit",
             "actor" => "root",
             "takeaway" => "committed abc",
             "why" => ~s({"reason":"ship"}),
             "undo" => ~s({"op":"revert_commit","args":{"sha":"abcdef1234"}}),
             "undone_by" => nil
           },
           %{
             "event_rowid" => 3,
             "topic" => "t1",
             "node" => "n1",
             "ts" => "2026-01-01T00:00:00Z",
             "kind" => "note",
             "actor" => "lili",
             "takeaway" => "plain note",
             "why" => "because",
             "undo" => nil,
             "undone_by" => nil
           }
         ]}

    def table("t1", "build_gates"),
      do:
        {:ok,
         [
           %{
             "node" => "n1",
             "gate_type" => "spec",
             "ref" => "r1",
             "state" => "submitted",
             "spec_path" => "docs/s.md",
             "updated_at" => "2026-01-02"
           },
           %{
             "node" => "n1",
             "gate_type" => "fix",
             "ref" => "r2",
             "state" => "committed",
             "commit" => "c0ffee123456",
             "updated_at" => "2026-01-01"
           }
         ]}

    def table("t1", "worktrees"),
      do: {:ok, [%{"name" => "wt1", "node" => "n1", "branch" => "b1", "state" => "live", "dirty" => 1}]}

    def table("t1", "proposals"),
      do:
        {:ok,
         [
           %{
             "id" => "p1",
             "kind" => "build_suggestion",
             "state" => "open",
             "node" => "n1",
             "body" => ~s({"title":"Add thing","patch":"+a\\n-b"})
           },
           %{"id" => "p2", "kind" => "other", "state" => "open"}
         ]}

    def table("t1", "sessions"),
      do:
        {:ok,
         [
           %{
             "id" => "n1",
             "name" => "worker",
             "sandbox_state" => "on",
             "access" => ~s({"writes":["src"],"network":false})
           },
           %{"id" => "n0", "name" => "boss", "is_root" => 1}
         ]}

    def table("t1", "ledger_entries"),
      do:
        {:ok,
         [
           %{"id" => "pol1", "type" => "policy", "text" => "NEVER push to main", "status" => "active"},
           %{"id" => "x", "type" => "decision", "text" => "nope"}
         ]}

    def table("t1", "grants"),
      do: {:ok, [%{"policy_id" => "g1", "state" => "open", "d12_class" => "net", "allows" => "pypi"}]}

    def table(_, _), do: {:ok, []}
  end

  defmodule FakeActions do
    def revert_commit(tid, sha, _),
      do:
        (
          send(:pa_test, {:revert, tid, sha})
          {:ok, %{}}
        )

    def audit_undo(tid, row, _),
      do:
        (
          send(:pa_test, {:undo, tid, row})
          {:ok, %{}}
        )

    def sandbox_ctl(tid, nid, op, _),
      do:
        (
          send(:pa_test, {:sb, tid, nid, op})
          {:ok, %{}}
        )
  end

  defmodule FakeWebActions do
    def revoke_policy(pid, opts),
      do:
        (
          send(:pa_test, {:revoke, pid, opts})
          {:ok, %{}}
        )
  end

  setup_all do
    unless Process.whereis(PoliankaWeb.Endpoint) do
      Application.put_env(
        :polianka,
        PoliankaWeb.Endpoint,
        Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
          secret_key_base: String.duplicate("a", 64),
          server: false
        )
      )

      start_supervised!(PoliankaWeb.Endpoint)
    end

    :ok
  end

  setup do
    Process.register(self(), :pa_test)
    tmp = Path.join(System.tmp_dir!(), "pa-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    keys = [:test_web_read, :test_web_actions, :test_pages_a_actions, :data_dir, :autologin]
    old = for k <- keys, into: %{}, do: {k, Application.fetch_env(:polianka, k)}
    Polianka.Config.put_test(:test_web_read, FakeRead)
    Polianka.Config.put_test(:test_web_actions, FakeWebActions)
    Polianka.Config.put_test(:test_pages_a_actions, FakeActions)
    Polianka.Config.put_test(:data_dir, tmp)
    Polianka.Config.delete_test(:autologin)

    on_exit(fn ->
      for {k, v} <- old do
        case v do
          {:ok, x} -> Application.put_env(:polianka, k, x)
          :error -> Application.delete_env(:polianka, k)
        end
      end
    end)

    {:ok, conn: build_conn() |> Plug.Test.init_test_session(user: "lili", live_socket_id: "x")}
  end

  defp live_t(conn, mod), do: live_isolated(conn, mod, session: %{"tid" => "t1"})

  test "build page: gates, worktrees, suggestions, revert", %{conn: conn} do
    {:ok, v, html} = live_t(conn, PoliankaWeb.PagesA.BuildLive)
    assert html =~ "gate-n1-spec-r1"
    assert has_element?(v, "#open-gates #gate-n1-spec-r1")
    assert has_element?(v, "#closed-gates #gate-n1-fix-r2")
    assert has_element?(v, "#wt-wt1", "dirty")
    assert has_element?(v, "#sg-p1", "Add thing")
    refute has_element?(v, "#sg-p2")
    v |> element("#gate-n1-fix-r2 button") |> render_click()
    assert_receive {:revert, "t1", "c0ffee123456"}
    assert has_element?(v, "#pa-msg", "Revert of c0ffee12 sent.")
  end

  test "audit page: rows newest first, undo", %{conn: conn} do
    {:ok, v, html} = live_t(conn, PoliankaWeb.PagesA.AuditLive)
    assert html =~ "committed abc"
    {a, _} = :binary.match(html, "audit-5")
    {b, _} = :binary.match(html, "audit-3")
    assert a < b
    assert has_element?(v, "#audit-3", "because")
    v |> element("#audit-5 button") |> render_click()
    assert_receive {:undo, "t1", _}
    refute has_element?(v, "#audit-3 button")
  end

  test "policies page: policies, grants, access, revoke", %{conn: conn} do
    {:ok, v, _} = live_t(conn, PoliankaWeb.PagesA.PoliciesLive)
    assert has_element?(v, "#pol-pol1", "NEVER")
    refute has_element?(v, "#pol-x")
    assert has_element?(v, "#policy-grants", "pypi")
    assert has_element?(v, "#acc-n1", "writes src")
    assert has_element?(v, "#acc-n0", "manager")
    v |> element("#pol-pol1 button") |> render_click()
    assert_receive {:revoke, "pol1", [topic: "t1"]}
  end

  test "sandbox page: per-session and topic controls", %{conn: conn} do
    {:ok, v, _} = live_t(conn, PoliankaWeb.PagesA.SandboxLive)
    assert has_element?(v, "#sb-n1", "on")
    assert has_element?(v, "#sb-n0", "off")
    v |> element("#sb-n0 button", "On") |> render_click()
    assert_receive {:sb, "t1", "n0", "on"}
    v |> element("#sandbox-topic button", "Re-probe") |> render_click()
    assert_receive {:sb, "t1", nil, "reprobe"}
  end

  test "pure helpers" do
    assert R.effect(%{"text" => "ask before net"}) == "ASK"
    assert R.effect(%{"fields" => %{"effect" => "deny"}}) == "DENY"
    assert R.access_text(%{}) == "read-only"
    assert R.undo_label(%{"op" => "revert_commit", "args" => %{"sha" => "1234567890"}}) == "Undo (revert 12345678)"
    assert [%{cls: "add"}, %{cls: "del"}, %{cls: "hunk"}] = PoliankaWeb.PagesA.BuildLive.diff_lines("+a\n-b\n@@ x")
  end

  test "a view-only process gets the refusing actions module on the lane A pages" do
    Process.put(:polianka_view_only, true)
    on_exit(fn -> Process.delete(:polianka_view_only) end)
    assert PoliankaWeb.PagesA.Common.actions() == PoliankaWeb.ViewOnly.Actions
    assert {:error, "read-only view"} = PoliankaWeb.PagesA.Common.actions().audit_undo("t1", 5, [])
    Process.delete(:polianka_view_only)
    refute PoliankaWeb.PagesA.Common.actions() == PoliankaWeb.ViewOnly.Actions
  end
end
