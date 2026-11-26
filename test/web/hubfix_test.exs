defmodule PoliankaWeb.HubfixTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias PoliankaWeb.{Read, Fixtures}
  @endpoint PoliankaWeb.Endpoint

  defmodule StubRead do
    def node(id),
      do: {:ok, %{id: id, name: "worker-a", status: "idle", model: "m", thinking: "low", topic: "t1", topic_name: "T"}}

    defp call(eid, cid),
      do: %{
        entry_id: eid,
        ord: String.to_integer(eid),
        kind: "tool_call",
        body: %{text: "", tool: %{name: "bash", call_id: cid, args_summary: "cmd #{cid}"}}
      }

    defp res(eid, cid, t),
      do: %{
        entry_id: eid,
        ord: String.to_integer(eid),
        kind: "tool_result",
        body: %{text: t, tool: %{name: "bash", call_id: cid, is_error: false}}
      }

    # B87: the page edge falls between call x (ord 2, older page) and its result (ord 3, newest page)
    def transcript("p87", opts) do
      case opts[:before] do
        nil ->
          {:ok,
           %{
             entries: [res("3", "x", "RESULT-X"), %{entry_id: "4", ord: 4, kind: "user", text: "after"}],
             cursor: 3,
             ext_results: %{},
             ext_calls: ["x"]
           }}

        3 ->
          {:ok,
           %{
             entries: [%{entry_id: "1", ord: 1, kind: "user", text: "first"}, call("2", "x")],
             cursor: nil,
             ext_results: %{"x" => res("3", "x", "RESULT-X")},
             ext_calls: []
           }}
      end
    end

    # B32: the newest page; a late entry (ord 3) is stored between rows already shown
    def transcript("p32", _opts) do
      ords = :persistent_term.get({__MODULE__, :p32}, [1, 2, 4])
      {:ok, %{entries: Enum.map(ords, &%{entry_id: "m#{&1}", ord: &1, kind: "user", text: "row-#{&1}"}), cursor: nil}}
    end

    def open_asks(_), do: {:ok, []}
    def models(_), do: {:ok, %{models: [], current: "m", effort: "low"}}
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
    :ok
  end

  describe "B87 Read.transcript outside pairs" do
    setup do
      Fixtures.start_core()
      ids = Fixtures.seed_topic(transcript: 0)

      e = fn i, kind, cid ->
        {"transcript_entry", "#{ids.child}/t#{i}", ids.child,
         %{
           "node" => ids.child,
           "entry_id" => "t#{i}",
           "ord" => i,
           "kind" => kind,
           "role" => "assistant",
           "body" => %{"text" => "#{kind} #{cid}", "tool" => %{"call_id" => cid, "name" => "bash"}}
         }}
      end

      ents = [e.(1, "tool_call", "a"), e.(2, "tool_call", "b"), e.(3, "tool_result", "a"), e.(4, "tool_result", "b")]
      Polianka.EventStore.entity_put_many(Fixtures.store(), ents, 5_000)
      {:ok, ids}
    end

    test "a pair the window cuts in two is reported on both pages", c do
      assert {:ok, %{entries: new, cursor: 3, ext_calls: calls, ext_results: r}} = Read.transcript(c.child, limit: 2)
      assert Enum.map(new, & &1["ord"]) == [3, 4] and r == %{} and Enum.sort(calls) == ["a", "b"]
      assert {:ok, %{entries: old, ext_results: r2, ext_calls: []}} = Read.transcript(c.child, limit: 2, before: 3)
      assert Enum.map(old, & &1["ord"]) == [1, 2]
      assert Map.keys(r2) |> Enum.sort() == ["a", "b"] and r2["b"]["ord"] == 4
    end
  end

  describe "B87 session page" do
    setup do
      Polianka.Config.put_test(:test_web_read, StubRead)
      on_exit(fn -> Polianka.Config.delete_test(:test_web_read) end)
      {:ok, conn: build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})}
    end

    test "a result whose call is on the older page waits for it, then joins its call row", %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/p87")
      refute has_element?(lv, "details.entry.tool[data-call=x]")
      assert has_element?(lv, ".entry.folded[data-call=x]")
      lv |> element(".tx-more button") |> render_click()
      assert has_element?(lv, "details.entry.tool[data-call=x]", "cmd x")
      assert render(lv) =~ "RESULT-X"
      assert length(Regex.scan(~r/<details[^>]*data-call="x"/, render(lv))) == 1
    end
  end

  describe "B32 transcript order" do
    setup do
      Polianka.Config.put_test(:test_web_read, StubRead)
      :persistent_term.put({StubRead, :p32}, [1, 2, 4])
      on_exit(fn -> Polianka.Config.delete_test(:test_web_read) end)
      {:ok, conn: build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})}
    end

    test "a late entry lands at its position, every row once", %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/p32")
      :persistent_term.put({StubRead, :p32}, [1, 2, 3, 4, 5])
      send(lv.pid, {:topic_events, "t1", [%{node: "p32", type: "transcript.entry"}]})
      html = render(lv)
      pos = for i <- 1..5, do: :binary.match(html, "row-#{i}") |> elem(0)
      assert pos == Enum.sort(pos)

      for i <- 1..5,
          do:
            assert(length(:binary.matches(html, "row-#{i}<")) <= 1 and length(Regex.scan(~r/id="e-m#{i}"/, html)) == 1)

      # appends alone keep the stream (no rebuild needed) and stay in order
      :persistent_term.put({StubRead, :p32}, [1, 2, 3, 4, 5, 6])
      send(lv.pid, {:topic_events, "t1", [%{node: "p32"}]})
      html = render(lv)
      assert :binary.match(html, "row-5") |> elem(0) < :binary.match(html, "row-6") |> elem(0)
    end
  end

  describe "B31 stale rootless topics" do
    alias PoliankaWeb.Sidebar
    @now ~U[2026-01-01 12:00:00Z]

    test "offline >10min with live non-root sessions is no_root" do
      t = %{id: "t1", online: false, updated_at: "2026-01-01T11:30:00Z"}
      assert {"no_root", _} = Sidebar.rel_stale(t, [%{id: "a", status: "running"}], @now)
      assert nil == Sidebar.rel_stale(t, [%{id: "a", status: "stopped"}], @now)
      assert nil == Sidebar.rel_stale(%{t | online: true}, [%{id: "a", status: "running"}], @now)
      assert nil == Sidebar.rel_stale(%{t | updated_at: "2026-01-01T11:55:00Z"}, [%{id: "a", status: "running"}], @now)
    end

    test "a live topic server (root connected or native edge up) overrides a stale online column" do
      t = %{id: "t1", online: false, updated_at: "2026-01-01T11:30:00Z"}
      live = [%{id: "a", status: "running"}]
      assert nil == Sidebar.rel_stale(t, live, @now, true)
      assert {"no_root", _} = Sidebar.rel_stale(%{t | online: true}, live, @now, false)
      # no live answer: the column decides (1 and true both mean online)
      assert nil == Sidebar.rel_stale(%{t | online: 1}, live, @now)
      assert {"no_root", _} = Sidebar.rel_stale(%{t | online: nil}, live, @now)
    end

    test "model carries the flag" do
      t = %{id: "t1", title: "T", online: false, updated_at: "2000-01-01T00:00:00Z"}
      m = Sidebar.model_topic(t, "r", [%{id: "r", status: "idle"}, %{id: "a", status: "running", created_at: "x"}])
      assert {"no_root", _} = m.rel_stale
    end
  end
end
