defmodule PoliankaWeb.HubcoreRowsUiTest do
  @moduledoc "Row 68 API wiring with fake actions."
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint PoliankaWeb.Endpoint

  defmodule FakeActions do
    defp me, do: Application.get_env(:polianka, :test_pid)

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

  test "row 68: JSON endpoint", %{conn: conn} do
    assert %{"deleted" => true} = conn |> jconn() |> delete("/api/nodes/n2") |> json_response(200)
    assert %{"error" => "manager_cannot_delete"} = conn |> jconn() |> delete("/api/nodes/n1") |> json_response(409)
  end
end
