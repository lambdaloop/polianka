defmodule PoliankaWeb.PagesATest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias PoliankaWeb.PagesA.Common
  alias PoliankaWeb.Read.PagesA, as: R
  alias PoliankaWeb.ViewOnly
  @endpoint PoliankaWeb.Endpoint

  defmodule FakeRead do
    # the page reads ask for projected rows; these stubs ignore the options
    def table(t, tb, _opts), do: table(t, tb)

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

    def table("t1", "sessions"),
      do: {:ok, [%{"id" => "n1", "name" => "worker"}, %{"id" => "n0", "name" => "boss", "is_root" => 1}]}

    def table(_, _), do: {:ok, []}
  end

  defmodule FakeActions do
    def audit_undo(tid, row, _),
      do:
        (
          send(:pa_test, {:undo, tid, row})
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
    keys = [:test_web_read, :test_pages_a_actions, :data_dir, :autologin]
    old = for k <- keys, into: %{}, do: {k, Application.fetch_env(:polianka, k)}
    Polianka.Config.put_test(:test_web_read, FakeRead)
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

  test "pure helpers" do
    assert R.undo_label(%{"op" => "revert_commit", "args" => %{"sha" => "1234567890"}}) == "Undo (revert 12345678)"
  end

  test "a view-only process gets the refusing actions module on the lane A pages" do
    Process.put(:polianka_view_only, true)
    on_exit(fn -> Process.delete(:polianka_view_only) end)
    assert Common.actions() == ViewOnly.Actions
    assert {:error, "read-only view"} = Common.actions().audit_undo("t1", 5, [])
    Process.delete(:polianka_view_only)
    refute Common.actions() == ViewOnly.Actions
  end
end
