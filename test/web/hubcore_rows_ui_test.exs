defmodule PoliankaWeb.HubcoreRowsUiTest do
  @moduledoc "Rows 68/101 UI + API wiring with fake actions."
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint PoliankaWeb.Endpoint

  defmodule FakeActions do
    defp me, do: Application.get_env(:polianka, :test_pid)

    def recovery_latest("t1", _),
      do:
        {:ok,
         %{
           "takeaway" => "after restart",
           "items" => [
             %{"kind" => "session", "id" => "n2", "name" => "worker", "status_now" => "stopped"},
             %{"kind" => "fix", "ref" => "f1"}
           ]
         }}

    def recovery_latest(_, _), do: {:ok, nil}

    def recovery_row(nid, act, opts),
      do:
        (
          send(me(), {:row, nid, act, opts})
          {:ok, "c1"}
        )

    def recovery_apply(tid, "fix", ref, _),
      do:
        (
          send(me(), {:apply, tid, ref})
          {:ok, "c2"}
        )

    def recovery_apply(_, _, _, _), do: {:error, {:bad_arg, "kind must be fix, with a ref"}}
    def delete_session("n1", _), do: {:error, :manager_cannot_delete}

    def delete_session(nid, _),
      do:
        (
          send(me(), {:deleted, nid})
          {:ok, %{"deleted" => true, "sessions" => [nid]}}
        )
  end

  setup_all do
    unless Process.whereis(PoliankaWeb.Endpoint) do
      Application.put_env(
        :polianka,
        PoliankaWeb.Endpoint,
        Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
          secret_key_base: String.duplicate("k", 64),
          server: false
        )
      )

      {:ok, pid} = PoliankaWeb.Endpoint.start_link()
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    end

    :ok
  end

  setup do
    auto = Application.get_env(:polianka, :autologin)
    Polianka.Config.delete_test(:autologin)
    Polianka.Config.put_test(:test_web_actions, FakeActions)
    Application.put_env(:polianka, :test_pid, self())

    on_exit(fn ->
      if auto, do: Polianka.Config.put_test(:autologin, auto)
      Polianka.Config.delete_test(:test_web_actions)
      Application.delete_env(:polianka, :test_pid)
    end)

    {:ok,
     conn:
       build_conn()
       |> Plug.Test.init_test_session(user: "lili", live_socket_id: "hc-s1")
       |> Plug.Conn.put_req_header("origin", "http://www.example.com")}
  end

  defp jconn(conn), do: Plug.Conn.put_req_header(conn, "content-type", "application/json")

  test "row 101: recovery page lists the briefing; rows and Apply now call the actions", %{conn: conn} do
    {:ok, v, html} = live(conn, "/t/t1/recovery")
    assert html =~ "after restart" and html =~ "worker"
    v |> element("#resume-n2") |> render_click()
    assert_receive {:row, "n2", "resume", _}
    v |> element("#kill-n2") |> render_click()
    assert_receive {:row, "n2", "kill", _}
    assert v |> element("#apply-f1") |> render_click() =~ "Applied fix f1"
    assert_receive {:apply, "t1", "f1"}
    {:ok, _, html} = live(conn, "/t/t2/recovery")
    assert html =~ "No recovery briefing"
  end

  test "row 101/68: JSON endpoints", %{conn: conn} do
    assert %{"items" => [_, _]} = conn |> get("/api/topics/t1/recovery/latest") |> json_response(200)

    assert conn
           |> jconn()
           |> post("/api/topics/t1/recovery/apply", JSON.encode!(%{kind: "fix", ref: "f1"}))
           |> json_response(200) == "c2"

    assert %{"error" => _} =
             conn
             |> jconn()
             |> post("/api/topics/t1/recovery/apply", JSON.encode!(%{kind: "ask"}))
             |> json_response(400)

    assert conn
           |> jconn()
           |> post("/api/nodes/n2/recovery", JSON.encode!(%{action: "resume_idle"}))
           |> json_response(200) == "c1"

    assert_receive {:row, "n2", "resume_idle", _}
    assert %{"deleted" => true} = conn |> jconn() |> delete("/api/nodes/n2") |> json_response(200)
    assert %{"error" => "manager_cannot_delete"} = conn |> jconn() |> delete("/api/nodes/n1") |> json_response(409)
  end
end
