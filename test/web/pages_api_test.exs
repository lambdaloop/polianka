defmodule PoliankaWeb.PagesApiTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias PoliankaWeb.ExtHttp.HostStore

  @endpoint PoliankaWeb.Endpoint

  @sessions [
    %{"id" => "n1", "name" => "manager", "model" => "opus", "cost_usd" => 1.5, "status" => "idle"},
    %{
      "id" => "n2",
      "name" => "worker",
      "model" => "sonnet",
      "cost_usd" => 0.25,
      "status" => "working",
      "parent" => "n1"
    },
    %{"id" => "n3", "name" => "helper", "model" => "sonnet", "cost_usd" => 0.5, "status" => "idle", "parent" => "n1"}
  ]

  defmodule FakeRead do
    @s [
      %{"id" => "n1", "name" => "manager", "model" => "opus", "cost_usd" => 1.5, "status" => "idle"},
      %{
        "id" => "n2",
        "name" => "worker",
        "model" => "sonnet",
        "cost_usd" => 0.25,
        "status" => "working",
        "parent" => "n1"
      },
      %{"id" => "n3", "name" => "helper", "model" => "sonnet", "cost_usd" => 0.5, "status" => "idle", "parent" => "n1"}
    ]
    def topics, do: {:ok, [%{id: "t1", title: "Alpha"}, %{id: "t2", title: "Beta"}]}

    def topic("t1"),
      do:
        {:ok,
         %{
           topic: %{"id" => "t1", "title" => "Alpha", "host" => "gpu7", "cost_usd" => 2.25},
           sessions: @s,
           manager: "n1"
         }}

    def topic(_), do: {:error, :not_found}
    def feed("t1", opts), do: {:ok, %{items: [%{"id" => "p1", "text" => "hi"}], cursor: nil, opts: Map.new(opts)}}
    def asks("t1", opts), do: {:ok, if(opts[:state] == "open", do: [%{"id" => "a1", "status" => "open"}], else: [])}
    def asks("t2", _), do: {:ok, [%{"id" => "a2", "status" => "open", "topic" => "t2"}]}
    def node("n1"), do: {:ok, %{"id" => "n1"}}
    def node(_), do: {:error, :not_found}
    def transcript("n1", opts), do: {:ok, %{entries: [], cursor: nil, before: opts[:before], limit: opts[:limit]}}
    def report("n1"), do: {:ok, %{"session" => "n1", "blocks" => []}}
    def report(_), do: {:error, :not_found}
    defdelegate workstations, to: PoliankaWeb.Read

    def table("t1", "grants"),
      do:
        {:ok,
         [
           %{
             "policy_id" => "p1",
             "d12_class" => "publish",
             "scope" => %{"hosts" => ["x.org"]},
             "state" => "open",
             "created_at" => "2026-01-01T00:00:00Z",
             "created_by" => "human"
           },
           %{
             "policy_id" => "p0",
             "d12_class" => "upload",
             "state" => "revoked",
             "created_at" => "2025-01-01T00:00:00Z",
             "revoked_at" => "2025-02-01T00:00:00Z"
           }
         ]}
  end

  defmodule FakeActions do
    defdelegate add_workstation(a), to: PoliankaWeb.Actions
    defdelegate revoke_workstation(a), to: PoliankaWeb.Actions

    def revoke_policy(pid, opts),
      do:
        (
          send(Application.get_env(:polianka, :test_pid), {:revoked, pid, opts})
          {:ok, %{}}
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
    dir = Path.join(System.tmp_dir!(), "ppapi-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = Application.get_env(:polianka, :data_dir)
    auto = Application.get_env(:polianka, :autologin)
    Polianka.Config.delete_test(:autologin)
    Polianka.Config.put_test(:data_dir, dir)
    Polianka.Config.put_test(:test_web_read, FakeRead)
    Polianka.Config.put_test(:test_web_actions, FakeActions)

    on_exit(fn ->
      if old, do: Polianka.Config.put_test(:data_dir, old), else: Polianka.Config.delete_test(:data_dir)
      if auto, do: Polianka.Config.put_test(:autologin, auto)
      Polianka.Config.delete_test(:test_web_read)
      Polianka.Config.delete_test(:test_web_actions)
      File.rm_rf(dir)
    end)

    {:ok,
     conn:
       build_conn()
       |> Plug.Test.init_test_session(user: "lili", live_socket_id: "api-s1")
       |> Plug.Conn.put_req_header("origin", "http://www.example.com")}
  end

  test "row 137: /api tree, topic, feed, asks, inbox, node, transcript as JSON", %{conn: conn} do
    assert [%{"id" => "t1"}, %{"id" => "t2"}] = conn |> get("/api/tree") |> json_response(200)
    assert %{"manager" => "n1", "sessions" => [_, _, _]} = conn |> get("/api/topics/t1") |> json_response(200)
    assert %{"error" => "not_found"} = conn |> get("/api/topics/zz") |> json_response(404)

    assert %{"items" => [%{"id" => "p1"}], "opts" => %{"limit" => 500}} =
             conn |> get("/api/topics/t1/feed?limit=9999") |> json_response(200)

    assert [%{"id" => "a1"}] = conn |> get("/api/topics/t1/asks?state=open") |> json_response(200)
    assert %{"asks" => asks} = conn |> get("/api/inbox") |> json_response(200)

    assert Enum.sort(Enum.map(asks, & &1["id"])) == ["a1", "a2"] and
             Enum.find(asks, &(&1["id"] == "a1"))["topic"] == "t1"

    assert %{"id" => "n1"} = conn |> get("/api/nodes/n1") |> json_response(200)
    assert %{"before" => 42, "limit" => 100} = conn |> get("/api/nodes/n1/transcript?before=42") |> json_response(200)
  end

  test "row 6: /n/:nid/report.json downloads the report", %{conn: conn} do
    c = get(conn, "/n/n1/report.json")
    assert %{"session" => "n1"} = json_response(c, 200)
    assert [cd] = Plug.Conn.get_resp_header(c, "content-disposition")
    assert cd =~ "report-n1.json"
    assert conn |> get("/n/zz/report.json") |> json_response(404)
  end

  test "row 142: hosts add (JSON only), list, delete", %{conn: conn} do
    assert conn |> post("/api/hosts", %{"alias" => "gpu9"}) |> json_response(415)

    c =
      conn
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> post("/api/hosts", JSON.encode!(%{alias: "gpu9"}))

    assert %{"alias" => "gpu9", "token" => tok} = json_response(c, 201)
    assert {:ok, "gpu9"} = HostStore.check(tok)
    assert Enum.any?(conn |> get("/api/hosts") |> json_response(200), &(&1["alias"] == "gpu9"))

    bad =
      conn
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> post("/api/hosts", JSON.encode!(%{alias: "bad name"}))

    assert %{"error" => _} = json_response(bad, 400)
    assert conn |> delete("/api/hosts/gpu9") |> json_response(415)

    assert conn
           |> Plug.Conn.put_req_header("x-requested-with", "fetch")
           |> delete("/api/hosts/gpu9")
           |> json_response(200)

    assert HostStore.check(tok) == :error
  end

  test "audit b2#4: /api mutations need a same-origin Origin or Referer", %{conn: conn} do
    bare =
      build_conn()
      |> Plug.Test.init_test_session(user: "lili", live_socket_id: "api-s3")
      |> Plug.Conn.put_req_header("content-type", "application/json")

    assert bare |> post("/api/hosts", JSON.encode!(%{alias: "x1"})) |> json_response(403)
    evil = Plug.Conn.put_req_header(bare, "origin", "https://evil.example")
    assert evil |> post("/api/hosts", JSON.encode!(%{alias: "x1"})) |> json_response(403)

    assert evil
           |> Plug.Conn.put_req_header("x-requested-with", "fetch")
           |> delete("/api/nodes/n2")
           |> json_response(403)

    # sec-fetch-site cross-site is refused even with a matching origin
    cs =
      conn
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("sec-fetch-site", "cross-site")

    assert cs |> post("/api/hosts", JSON.encode!(%{alias: "x1"})) |> json_response(403)
    ref = bare |> Plug.Conn.put_req_header("referer", "http://www.example.com/t/t1")
    assert ref |> post("/api/hosts", JSON.encode!(%{alias: "x2"})) |> json_response(201)
    # reads stay open
    assert build_conn()
           |> Plug.Test.init_test_session(user: "lili", live_socket_id: "api-s3")
           |> get("/api/hosts")
           |> json_response(200)

    # forwarded host from a loopback proxy (tailscale serve) counts as ours, not from others
    fwd =
      bare
      |> Plug.Conn.put_req_header("x-forwarded-host", "hub.ts.net")
      |> Plug.Conn.put_req_header("x-forwarded-proto", "https")
      |> Plug.Conn.put_req_header("origin", "https://hub.ts.net")

    assert fwd |> post("/api/hosts", JSON.encode!(%{alias: "x3"})) |> json_response(201)
    assert %{fwd | remote_ip: {100, 64, 0, 9}} |> post("/api/hosts", JSON.encode!(%{alias: "x4"})) |> json_response(403)
  end

  test "audit addendum: session cookie is Secure over https (trusted proxy) and carries max_age" do
    ck = fn c ->
      c |> Plug.Conn.get_resp_header("set-cookie") |> Enum.find("", &String.starts_with?(&1, "_polianka_elixir="))
    end

    plain = build_conn() |> get("/login") |> ck.()
    assert plain =~ "max-age=2592000" and not (String.downcase(plain) =~ "; secure")
    https = build_conn() |> Plug.Conn.put_req_header("x-forwarded-proto", "https") |> get("/login") |> ck.()
    assert String.downcase(https) =~ "; secure"
    # an untrusted peer can't claim https
    other =
      %{build_conn() | remote_ip: {100, 64, 0, 9}}
      |> Plug.Conn.put_req_header("x-forwarded-proto", "https")
      |> get("/login")
      |> ck.()

    refute String.downcase(other) =~ "; secure"
    Polianka.Config.put_test(:test_session_max_age, 3600)

    try do
      assert build_conn() |> get("/login") |> ck.() =~ "max-age=3600"
    after
      Polianka.Config.delete_test(:test_session_max_age)
    end
  end

  test "row 139: /metrics is prometheus text; API and metrics answer 401 without login" do
    c = build_conn() |> Plug.Test.init_test_session(user: "lili", live_socket_id: "api-s2") |> get("/metrics")
    body = response(c, 200)
    assert body =~ ~r/^polianka_topics_online \d+$/m and body =~ ~r/^polianka_beam_processes \d+$/m
    assert build_conn() |> get("/metrics") |> response(401)
    assert build_conn() |> get("/api/tree") |> json_response(401)
    assert build_conn() |> get("/n/n1/report.json") |> json_response(401)
  end

  test "row 16: cost page totals by model and lists sessions by cost", %{conn: conn} do
    {:ok, _v, html} = live_isolated(conn, PoliankaWeb.CostLive, session: %{"tid" => "t1"})
    assert html =~ "$2.25"
    [_, models] = Regex.run(~r/id="cost-models"(.*?)<\/table>/s, html)
    assert models =~ "opus" and models =~ "$1.50" and models =~ "$0.75"
    [_, rows] = Regex.run(~r/id="cost-sessions"(.*?)<\/table>/s, html)

    assert :binary.match(rows, "manager") < :binary.match(rows, "helper") and
             :binary.match(rows, "helper") < :binary.match(rows, "worker")

    assert PoliankaWeb.CostLive.by_model(@sessions) == [{"opus", 1.5, 1}, {"sonnet", 0.75, 2}]
  end

  test "row 49: topic head shows online pill, host, manager model, cost and links cost/settings", %{conn: conn} do
    {:ok, _v, html} = live_isolated(conn, PoliankaWeb.TopicLive, session: %{"tid" => "t1"})
    assert html =~ ~s(id="online-pill") and html =~ "offline", html

    assert html =~ ~r/id="host-pill"[^>]*>gpu7/ and html =~ ~r/id="model-pill"[^>]*>opus/ and
             html =~ ~r/id="cost-pill"[^>]*>\$2.25/

    assert html =~ ~s(href="/t/t1/cost") and html =~ ~s(href="/t/t1/settings")
  end

  test "row 18: grants page lists open and past grants and revokes", %{conn: conn} do
    Application.put_env(:polianka, :test_pid, self())
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.GrantsLive, session: %{"tid" => "t1"})
    [_, open] = Regex.run(~r/id="grants-open"(.*?)<\/table>/s, html)
    assert open =~ "publish" and open =~ "hosts: x.org" and open =~ "never"
    [_, past] = Regex.run(~r/id="grants-past"(.*?)<\/table>/s, html)
    assert past =~ "upload" and past =~ "revoked"
    assert v |> element("#grant-p1 button") |> render_click() =~ "Grant revoked."
    assert_receive {:revoked, "p1", [topic: "t1"]}
  end
end
