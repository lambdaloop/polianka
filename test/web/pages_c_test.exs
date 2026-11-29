defmodule PoliankaWeb.PagesCTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Read.PagesC

  @endpoint PoliankaWeb.Endpoint

  defmodule FakeRead do
    def topic("t1"),
      do:
        {:ok,
         %{
           topic: %{"id" => "t1", "title" => "Alpha", "online" => 1},
           sessions: [
             %{
               "id" => "n1",
               "name" => "mgr",
               "title" => "Manager",
               "created_at" => "2026-01-01T00:00:00Z",
               "prompt" => ~s({"template_hash":"abc123def4567890","label":"manager v3","layers":["base","mgr"]})
             },
             %{
               "id" => "n2",
               "name" => "res",
               "created_at" => "2026-01-02T00:00:00Z",
               "prompt" => %{"template_hash" => "abc123def4567890"}
             },
             %{"id" => "n3", "name" => "old", "created_at" => "2025-01-01T00:00:00Z", "prompt" => nil}
           ],
           manager: "n1"
         }}

    def topic(_), do: {:error, :not_found}
    def topics, do: {:ok, [%{"id" => "t1"}]}

    def table("t1", "subagents") do
      now = DateTime.utc_now() |> DateTime.to_iso8601()

      {:ok,
       [
         %{
           "id" => "s1",
           "node" => "n1",
           "status" => "done",
           "description" => "old job",
           "started_at" => "2026-01-01T00:00:00Z"
         },
         %{
           "id" => "bg:s2",
           "node" => "n1",
           "status" => "running",
           "description" => "build docs",
           "started_at" => now,
           "last_activity_at" => now
         },
         %{"id" => "s3", "node" => "n2", "status" => "failed", "description" => "gone", "deleted" => 1}
       ]}
    end

    def table(_, _), do: {:ok, []}
    def workstations, do: {:ok, [%{"alias" => "ws1", "status" => "online"}]}
    def pairings_pending, do: {:ok, [%{"code" => "PC1", "alias" => "laptop"}]}
  end

  defmodule FakeActs do
    defp tell(m), do: send(Application.get_env(:polianka, :pages_test_pid), m)

    def add_host(a),
      do:
        (
          tell({:add, a})
          {:ok, a}
        )

    def revoke_host(a),
      do:
        (
          tell({:revoke, a})
          {:ok, a}
        )

    def decide_pair(c, ok),
      do:
        (
          tell({:pair, c, ok})
          {:ok, c}
        )

    def backup,
      do:
        (
          tell(:backup)
          {:ok, "/tmp/b.db"}
        )

    def revoke_sessions(us),
      do:
        (
          tell({:revoke_sessions, us})
          {:ok, 3}
        )

    def reload_users, do: {:ok, 2}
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
    dir = Path.join(System.tmp_dir!(), "ppagesc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = Application.get_env(:polianka, :data_dir)

    envs = [
      data_dir: dir,
      test_web_read: FakeRead,
      test_pages_c_actions: FakeActs,
      pages_test_pid: self(),
      test_pages_c_users: ["lili", "bob"],
      test_pages_c_store_info: %{"events" => 42}
    ]

    for {k, v} <- envs, do: Application.put_env(:polianka, k, v)

    on_exit(fn ->
      for {k, _} <- envs, do: Application.delete_env(:polianka, k)
      Polianka.Config.delete_test(:test_pages_c_events)
      if old, do: Polianka.Config.put_test(:data_dir, old)
      File.rm_rf(dir)
    end)

    {:ok, conn: build_conn()}
  end

  test "28: sub-agents page lists live first, hides deleted", %{conn: conn} do
    {:ok, _v, html} = live_isolated(conn, PoliankaWeb.SubagentsLive, session: %{"tid" => "t1"})
    assert html =~ "build docs" and html =~ "old job" and html =~ "Manager"
    refute html =~ "gone"
    assert html =~ "1 live" and html =~ "2 total"
    {a, _} = :binary.match(html, "build docs")
    {b, _} = :binary.match(html, "old job")
    assert a < b
  end

  test "34: admin page shows hosts, pairings, users and runs ops", %{conn: conn} do
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.AdminLive)
    assert html =~ "ws1" and html =~ "PC1" and html =~ "lili, bob" and html =~ "42"
    v |> element("#add-host") |> render_submit(%{"alias" => "ws2"})
    assert_received {:add, "ws2"}
    v |> element("#revoke-ws1") |> render_click()
    assert_received {:revoke, "ws1"}
    v |> element("#approve-PC1") |> render_click()
    assert_received {:pair, "PC1", true}
    v |> element("#reject-PC1") |> render_click()
    assert_received {:pair, "PC1", false}
    assert v |> element("#backup") |> render_click() =~ "backup done /tmp/b.db"
    assert v |> element("#revoke-sessions") |> render_click() =~ "signed out 3 sessions"
    assert_received {:revoke_sessions, ["lili", "bob"]}
  end

  test "37: prompt versions grouped by template hash, detail page", %{conn: conn} do
    {:ok, _v, html} = live_isolated(conn, PoliankaWeb.PromptsLive)
    assert html =~ "manager v3" and html =~ "abc123def456" and html =~ "2 sessions" and html =~ "base"
    {:ok, _v, html} = live_isolated(conn, PoliankaWeb.PromptsLive, session: %{"hash" => "abc123def4567890"})
    assert html =~ ~s(href="/n/n2")
    {:ok, _v, html} = live_isolated(conn, PoliankaWeb.PromptsLive, session: %{"hash" => "zzz"})
    assert html =~ "not found"
  end

  defp ev(rowid, type, take, payload \\ %{}, extra \\ %{}),
    do:
      Map.merge(
        %{
          "rowid" => rowid,
          "type" => type,
          "takeaway" => take,
          "node" => "n1",
          "class" => "behavior",
          "payload" => payload
        },
        extra
      )

  test "B149: a digest that hit the event limit says that older unseen events are not listed" do
    full = fn _tid, _since, limit -> {:ok, for(i <- 1..limit, do: ev(i, "tool.called", "noise"))} end
    Polianka.Config.put_test(:test_pages_c_events, full)
    assert {:ok, %{truncated: true}} = PagesC.digest("t1", "lili", 0)

    few = fn _tid, _since, _limit -> {:ok, [ev(1, "tool.called", "noise")]} end
    Polianka.Config.put_test(:test_pages_c_events, few)
    assert {:ok, %{truncated: false}} = PagesC.digest("t1", "lili", 0)
  end

  test "56: digest build groups, pairs asks, collapses watches, caps fyi" do
    evs = [
      ev(1, "post.created", "plan: do X", %{"level" => "plan"}),
      ev(2, "result.created", "speedup 2x", %{"result" => %{"key" => true}}),
      ev(3, "ask.created", "which GPU?", %{"id" => "a1"}),
      ev(4, "ask.answered", nil, %{"ask" => "a1", "answer" => %{"option" => "A100"}}),
      ev(5, "ask.created", "deploy?", %{"id" => "a2"}),
      ev(6, "watch.event", "job failed", %{"watch" => "w1", "kind" => "failed"}),
      ev(7, "watch.event", "job failed", %{"watch" => "w1", "kind" => "failed"}),
      ev(8, "post.created", "f1", %{"level" => "fyi"}),
      ev(9, "post.created", "f2", %{"level" => "fyi"}),
      ev(10, "post.created", "f3", %{"level" => "fyi"}),
      ev(11, "result.created", nil),
      ev(12, "tool.called", "noise"),
      ev(13, "ledger.appended", "fact: x", %{"kind" => "entry", "entry" => %{"type" => "fact"}})
    ]

    d = PagesC.build(evs, %{"n1" => "Manager"}, nil)
    texts = Enum.map(d.behavior, & &1["text"])
    assert hd(texts) == "plan: do X"
    assert Enum.at(d.behavior, 1)["text"] == "deploy?"
    assert "Asked & answered: which GPU? → A100" in texts
    assert [%{"text" => "job failed (×2)"}] = d.infra
    refute "f3" in texts
    refute "noise" in texts
    assert d.more == 1 and d.missing_takeaway == 1 and d.max_rowid == 13
    assert d.counts == %{results: 1, key: 1, asks: 2, open: 1, watch_fail: 2}
  end

  test "56: digest page renders and mark-read advances the marker", %{conn: conn} do
    me = self()

    Polianka.Config.put_test(:test_pages_c_events, fn tid, since, _ ->
      send(me, {:since, since})
      {:ok, if(since, do: [], else: [ev(5, "result.created", "big win")] |> Enum.map(&Map.put(&1, "topic", tid)))}
    end)

    {:ok, v, html} =
      live_isolated(conn, PoliankaWeb.DigestLive,
        session: %{"tid" => "t1", "user" => "u#{System.unique_integer([:positive])}"}
      )

    assert html =~ "big win" and html =~ "Manager"
    assert v |> element("#mark-seen") |> render_click() =~ "Nothing new"
    assert_received {:since, 5}
  end

  test "routes exist" do
    paths = Enum.map(PoliankaWeb.Router.__routes__(), & &1.path)
    for p <- ~w(/t/:tid/subagents /t/:tid/digest /admin /prompts /prompts/:hash), do: assert(p in paths)
  end

  test "digest survives non-map stored answers" do
    evs = [
      ev(1, "ask.created", "which GPU?", %{"id" => "a1"}),
      ev(2, "ask.answered", nil, %{"ask" => "a1", "answer" => "A100"}),
      ev(3, "ask.answered", nil, %{"ask" => "zz", "answer" => ["x"]}),
      ev(4, "ask.answered", nil, %{"ask" => "zz2", "answer" => %{"answers" => ["a"], "option" => %{"id" => 1}}})
    ]

    d = PagesC.build(evs, %{}, nil)
    assert inspect(d) =~ "A100"
  end
end
