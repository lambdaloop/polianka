defmodule PoliankaWeb.ViewOnlyTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint PoliankaWeb.Endpoint

  defmodule VRead do
    def node("n1"), do: {:ok, %{"id" => "n1", "name" => "lead", "topic" => "t1", "status" => "running", "model" => "m"}}
    def node(_), do: {:error, :not_found}

    def topic("t1"),
      do:
        {:ok,
         %{
           topic: %{"online" => true},
           sessions: [%{"id" => "n1", "name" => "lead", "topic" => "t1", "status" => "running"}]
         }}

    def watches(_), do: {:ok, []}
    def transcript(_, _), do: {:ok, %{entries: [], cursor: nil}}
    def open_asks(_), do: {:ok, []}
    def models(_), do: {:ok, %{models: [], current: "m", effort: "high"}}
    def table(_, _), do: {:ok, []}
  end

  setup_all do
    Application.put_env(
      :polianka,
      PoliankaWeb.Endpoint,
      Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
        secret_key_base: String.duplicate("k", 64),
        server: false
      )
    )

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    unless Process.whereis(PoliankaWeb.Endpoint), do: start_supervised!(PoliankaWeb.Endpoint)
    Application.put_env(:polianka, :test_web_read, VRead)
    on_exit(fn -> Application.delete_env(:polianka, :test_web_read) end)
    :ok
  end

  defp ctx, do: %{session: "n1", topic: "t1", key: "k1", ts: "2026-11-23T00:00:00Z", proj: nil}
  defp cookie_conn(c), do: build_conn() |> put_req_cookie(c["name"], c["cookie"])

  test "hub_view_cookie mints a <=1 h read-only cookie and audits without leaking it" do
    {:ok, [ev], %{"text" => text, "details" => c}} =
      Polianka.Tools.Hub.build("hub_view_cookie", %{"minutes" => 500}, ctx())

    assert c["name"] == "_polianka_elixir"
    assert c["base_url"] == Polianka.Config.Schema.Misc.default_view_base_url()
    now = System.os_time(:second)
    assert c["exp"] <= now + 3600 and c["exp"] > now + 3500
    assert text =~ "export PE_COOKIE='#{c["cookie"]}'"
    assert ev["type"] == "view_cookie.issued"
    refute inspect(ev) =~ c["cookie"]
    assert ev |> inspect() =~ "n1"
  end

  test "the topic link's view_cookie question mints on core's clock and refuses a bad ask" do
    assert {:ok, c} = PoliankaWeb.ViewOnly.mint_for_topic(%{"viewer" => "n1", "minutes" => 500})
    now = System.os_time(:second)
    assert c["name"] == "_polianka_elixir"
    assert c["exp"] <= now + 3600 and c["exp"] > now + 3500
    assert {:error, _} = PoliankaWeb.ViewOnly.mint_for_topic(%{"viewer" => "", "minutes" => 5})
    assert {:error, _} = PoliankaWeb.ViewOnly.mint_for_topic(%{"viewer" => "n1", "minutes" => 0})
    assert {:error, _} = PoliankaWeb.ViewOnly.mint_for_topic(%{"minutes" => 5})
  end

  test "the sidebar's own read events are allowed for a view-only viewer" do
    for ev <- ~w(prefetch side_done), do: assert(ev in PoliankaWeb.ViewOnly.read_events())
  end

  test "view-only cookie: GET page works, POST refused, write events refused" do
    c = PoliankaWeb.ViewOnly.mint("n1", System.os_time(:second) + 600)
    conn = get(cookie_conn(c), "/n/n1")
    assert html_response(conn, 200)

    conn = post(cookie_conn(c), "/logout", %{})
    assert conn.status == 403
    assert conn.resp_body =~ "read-only view"

    {:ok, lv, _} = live(cookie_conn(c), "/n/n1")
    html = render_hook(lv, "send", %{"text" => "hi"})
    _ = html
    assert %{flash: %{"error" => "read-only view"}} = :sys.get_state(lv.pid).socket.assigns
    # reading events still pass
    assert render_hook(lv, "jobs_open", %{}) =~ ~s(id="jobs-dlg")
  end

  test "B207: a view-only cookie never gets the live dashboard" do
    c = PoliankaWeb.ViewOnly.mint("n1", System.os_time(:second) + 600)
    conn = get(cookie_conn(c), "/dashboard")
    assert conn.status == 403
    assert conn.resp_body =~ "read-only view"
  end

  test "expired view-only cookie is refused" do
    now = System.os_time(:second)
    c = PoliankaWeb.ViewOnly.mint("n1", now - 10, now - 100)
    conn = get(cookie_conn(c), "/n/n1")
    assert redirected_to(conn) =~ "/login"
    assert {:error, {:redirect, %{to: "/login"}}} = live(cookie_conn(c), "/n/n1")
  end
end
