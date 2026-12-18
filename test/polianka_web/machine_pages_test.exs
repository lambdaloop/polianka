defmodule PoliankaWeb.MachinePagesTest do
  @moduledoc """
  Lane L2 (spec c15): a machine's pages endpoint for the topics it homes (session pages and the topic page), and the
  redirects between it and the hub:
  hub -> home while the machine serves the topic, home -> hub when it no longer does, a moved or released topic
  sent on to its new home through the hub (never straight back to the old machine).

  The homed topic's node is `Polianka.MachineNodeFx`: its event store owns `topic.db` in its own process and its
  `cli.sock` answers the endpoint's reads and sends; the endpoint never opens the file.
  """
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Polianka.EventStore.Sql
  alias Polianka.Machine.Pages
  alias Polianka.MachineNodeFx, as: Fx
  alias Polianka.Pages.Send
  alias Polianka.Records.Store
  alias PoliankaWeb.{HomeRedirect, MachineGate}

  @endpoint PoliankaWeb.HomeEndpoint
  @tid "t_mach"
  @nid "n_mach1"
  @hub "http://hub.test:4000"

  @doc false
  def whois(_conn), do: "lili@tailnet"

  setup do
    dir = Path.join(System.tmp_dir!(), "mp_#{System.unique_integer([:positive])}")
    node = Fx.start(dir, @tid, &Fx.seed_entry(&1, @nid, "e1", 1, "hello"))
    st = node.store
    Fx.tables(@tid, [{"sessions", @nid, %{"id" => @nid, "topic" => @tid, "status" => "idle", "title" => "S"}}])

    prev = Application.get_env(:polianka, PoliankaWeb.HomeEndpoint)
    Application.put_env(:polianka, PoliankaWeb.HomeEndpoint, secret_key_base: String.duplicate("k", 64))
    Application.put_env(:polianka, :tailscale_whois, {__MODULE__, :whois})
    Application.put_env(:polianka, :page_allowed_logins, ["lili@tailnet"])
    Application.put_env(:polianka, :page_hub_url, @hub)
    Application.put_env(:polianka, :machine_pages_serves_ms, 0)
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    start_supervised!({Pages, topics_dir: dir, host: "m1", server: false, port: 4998})

    on_exit(fn ->
      for k <- [:tailscale_whois, :page_allowed_logins, :page_hub_url, :machine_pages_serves_ms],
          do: Application.delete_env(:polianka, k)

      if prev,
        do: Application.put_env(:polianka, PoliankaWeb.HomeEndpoint, prev),
        else: Application.delete_env(:polianka, PoliankaWeb.HomeEndpoint)

      File.rm_rf(dir)
    end)

    %{st: st, dir: dir, cli: node.cli}
  end

  defp until(fun, left \\ 100) do
    cond do
      fun.() -> true
      left == 0 -> false
      true -> Process.sleep(10) && until(fun, left - 1)
    end
  end

  # every SQLite open in this BEAM while `fun` runs: `{pid, path}`
  defp opens(fun) do
    me = self()
    tracer = spawn(fn -> collect(me, []) end)
    :erlang.trace_pattern({Exqlite.Sqlite3, :open, :_}, true, [:global])
    :erlang.trace(:all, true, [:call, {:tracer, tracer}])

    try do
      fun.()
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Exqlite.Sqlite3, :open, :_}, false, [:global])
    end

    send(tracer, {:done, me})

    receive do
      {:opens, o} -> o
    after
      2_000 -> flunk("tracer gone")
    end
  end

  defp collect(me, acc) do
    receive do
      {:trace, pid, :call, {Exqlite.Sqlite3, :open, [path | _]}} -> collect(me, [{pid, path} | acc])
      {:done, ^me} -> send(me, {:opens, Enum.reverse(acc)})
      _ -> collect(me, acc)
    end
  end

  defp authed, do: build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})
  defp page, do: MachineGate.route("/n/#{@nid}", %{"nid" => @nid})

  test "an open sidebar hears every homed topic move, with no session page open" do
    Phoenix.PubSub.subscribe(Polianka.PubSub, Pages.any_hint_topic())
    assert_receive {:machine_hint, @tid}, 2_000
  end

  test "a homed topic is served here, the rest goes to the hub", %{dir: dir} do
    assert Pages.topics() == [@tid]
    assert Pages.serves?(@tid)
    assert page() == :pass
    assert MachineGate.route("/", %{}) == {:to, "/machine"}
    assert MachineGate.route("/inbox", %{}) == {:to, @hub <> "/inbox"}
    assert MachineGate.route("/n/n_other", %{"nid" => "n_other"}) == {:to, @hub <> "/n/n_other"}
    assert File.read!(Pages.address_file(dir)) =~ ":4998"
  end

  test "moved to another machine, or released here: the page goes to the hub", %{st: st, dir: dir, cli: cli} do
    {:ok, _} = Store.want(st, "hub", "topic_home", @tid, owner: "node:" <> @tid, topic: @tid, data: %{"home" => "m2"})
    refute Pages.serves?(@tid)
    assert page() == {:to, @hub <> "/n/#{@nid}"}
    conn = get(authed(), "/n/#{@nid}?x=1")
    assert redirected_to(conn, 302) == @hub <> "/n/#{@nid}?x=1&from_home=m1"

    {:ok, _} = Store.want(st, "hub", "topic_home", @tid, owner: "node:" <> @tid, topic: @tid, data: %{"home" => "m1"})
    assert Pages.serves?(@tid)

    stop_supervised!(cli)
    File.rm_rf!(Path.join(dir, @tid))
    :ok = Pages.Readers.rescan()
    assert Pages.topics() == []
    assert page() == {:to, @hub <> "/n/#{@nid}"}
  end

  test "the session page and the machine index render on the machine endpoint" do
    {:ok, _lv, html} = live(authed(), "/n/#{@nid}")
    assert html =~ "hello"
    {:ok, _lv, html} = live(authed(), "/machine")
    assert html =~ @tid
    refute html =~ "topic node not running"
    assert redirected_to(get(authed(), "/"), 302) == "/machine"
  end

  test "a record stored after mount reaches the open session page (hint from the readers, no hub)", %{st: st} do
    {:ok, lv, html} = live(authed(), "/n/#{@nid}")
    assert html =~ "hello"
    refute html =~ "fresh words"
    t0 = System.monotonic_time(:millisecond)
    Fx.entry(st, @nid, "e2", 2, "fresh words")
    assert until(fn -> render(lv) =~ "fresh words" end)
    assert System.monotonic_time(:millisecond) - t0 < 1_000
  end

  test "the old reads of the session page run in the homed topic's node, not a missing event store" do
    sql = "SELECT count(*) FROM entities WHERE kind = 'transcript_entry' AND topic = ?1"
    assert {:ok, [[1]]} = PoliankaWeb.Read.q(sql, [@nid], 1_000)
    assert Pages.topic_of(@nid) == @tid
    # only reads go over the socket
    assert {:error, {:node, _}} = Pages.call(@tid, {:q, "DELETE FROM entities", []})
  end

  test "session rows are the node's tables, not a fold of its log" do
    assert %{"result" => %{"status" => "idle"}} = json_response(get(authed(), "/home/api/read/node?nid=#{@nid}"), 200)
    Fx.tables(@tid, [{"sessions", @nid, %{"id" => @nid, "topic" => @tid, "status" => "working", "title" => "S"}}], 2)

    assert %{"result" => %{"status" => "working"}} =
             json_response(get(authed(), "/home/api/read/node?nid=#{@nid}"), 200)
  end

  test "read and send with the store owned by the node's process: the endpoint opens no topic.db", %{st: st} do
    o =
      opens(fn ->
        assert Send.on?(@nid)
        {:ok, lv, html} = live(authed(), "/n/#{@nid}")
        assert html =~ "hello"
        assert json_response(get(authed(), "/home/api/read/transcript?nid=#{@nid}&limit=10"), 200)["result"]
        lv |> form("#composer-#{@nid}", %{"text" => "from the machine"}) |> render_submit(%{"idem" => "i-m1"})
      end)

    assert o == [], "SQLite opens in the endpoint's BEAM: #{inspect(o)}"
    # the node wrote it, in its own store
    assert [r] = st |> Store.list() |> Enum.filter(&(&1.kind == "message"))
    assert r.topic == @tid
    assert inspect(r.data) =~ "from the machine"
  end

  test "a start card filed in the node opens and is answered in the node, not from this BEAM's copy" do
    aid = "a_mach_start"

    ask = %{
      "id" => aid,
      "topic" => @tid,
      "node" => @nid,
      "status" => "open",
      "irreversible_class" => "access",
      "takeaway" => "start jcode-core?",
      "access" => ~s({"op":"start","session_name":"jcode-core"})
    }

    Fx.tables(@tid, [{"sessions", @nid, %{"id" => @nid, "topic" => @tid, "status" => "idle"}}, {"asks", aid, ask}], 2)
    assert {:ok, %{}} = PoliankaWeb.Components.StartCard.load(aid, topic: @tid)

    me = self()
    :erlang.trace_pattern({Polianka.Machine.Pages.Node, :run, 3}, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, me}])

    try do
      PoliankaWeb.Actions.Sessions.answer_ask(aid, "start", node: @nid, idem_key: "start-pop:m")
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Polianka.Machine.Pages.Node, :run, 3}, false, [:local])
    end

    assert_receive {:trace, _, :call, {Polianka.Machine.Pages.Node, :run, [{:answer, ^aid, "start", opts}, @tid, _]}}
    assert opts[:idem_key] == "start-pop:m"
    refute Keyword.has_key?(opts, :node)
  end

  test "archiving and unarchiving a topic served here runs in its node, which holds topic.db" do
    me = self()
    :erlang.trace_pattern({Polianka.Machine.Pages.Node, :run, 3}, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, me}])

    try do
      assert {tag, _} = PoliankaWeb.Actions.archive_topic(@tid)
      assert tag in [:ok, :error]
      assert {tag, _} = PoliankaWeb.Actions.unarchive_topic(@tid)
      assert tag in [:ok, :error]
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Polianka.Machine.Pages.Node, :run, 3}, false, [:local])
    end

    assert_receive {:trace, _, :call,
                    {Polianka.Machine.Pages.Node, :run, [{:archive_topic, true, "human", "web"}, @tid, _]}}

    assert_receive {:trace, _, :call,
                    {Polianka.Machine.Pages.Node, :run, [{:unarchive_topic, "human", "web"}, @tid, _]}}
  end

  test "checking, moving and undoing a topic's folder served here runs in its node, which holds topic.db" do
    me = self()
    :erlang.trace_pattern({Polianka.Machine.Pages.Node, :run, 3}, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, me}])

    try do
      for r <- [
            PoliankaWeb.Actions.topic_move_preview(@tid, "/tmp/mv-x"),
            PoliankaWeb.Actions.topic_move(@tid, "/tmp/mv-x", "h"),
            PoliankaWeb.Actions.topic_move_undo(@tid),
            PoliankaWeb.Actions.topic_move_request(@tid, "/tmp/mv-x", "h"),
            PoliankaWeb.Actions.topic_move_browse(@tid, "/tmp"),
            PoliankaWeb.Actions.topic_registry_follow(@tid)
          ],
          do: assert(elem(r, 0) in [:ok, :error])
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Polianka.Machine.Pages.Node, :run, 3}, false, [:local])
    end

    assert_receive {:trace, _, :call,
                    {Polianka.Machine.Pages.Node, :run, [{:topic_move_preview, "/tmp/mv-x"}, @tid, _]}}

    assert_receive {:trace, _, :call, {Polianka.Machine.Pages.Node, :run, [{:topic_move, "/tmp/mv-x", "h"}, @tid, _]}}
    assert_receive {:trace, _, :call, {Polianka.Machine.Pages.Node, :run, [{:topic_move_undo}, @tid, _]}}

    assert_receive {:trace, _, :call,
                    {Polianka.Machine.Pages.Node, :run, [{:topic_move_request, "/tmp/mv-x", "h"}, @tid, _]}}

    # the folder browser reads the topic's folder there too: the machine's copy may not have it
    assert_receive {:trace, _, :call, {Polianka.Machine.Pages.Node, :run, [{:topic_move_browse, "/tmp", _}, @tid, _]}}
    assert_receive {:trace, _, :call, {Polianka.Machine.Pages.Node, :run, [{:topic_registry_follow}, @tid, _]}}
  end

  test "archiving a topic whose node is down says so instead of writing a copy", %{cli: cli} do
    stop_supervised!(cli)
    Application.put_env(:polianka, :machine_pages_call_ms, 300)
    on_exit(fn -> Application.delete_env(:polianka, :machine_pages_call_ms) end)

    assert {:error, msg} = PoliankaWeb.Actions.archive_topic(@tid)
    assert msg =~ "the topic's node did not answer"
  end

  test "the topic's node is down: the page and the reads say so at once", %{cli: cli} do
    stop_supervised!(cli)
    Application.put_env(:polianka, :machine_pages_call_ms, 300)
    on_exit(fn -> Application.delete_env(:polianka, :machine_pages_call_ms) end)

    {us, conn} = :timer.tc(fn -> get(authed(), "/n/#{@nid}") end)
    assert conn.status == 503 and conn.resp_body =~ "not running"
    assert us < 100_000

    {us, conn} = :timer.tc(fn -> get(authed(), "/home/api/read/node?nid=#{@nid}") end)
    assert %{"error" => "node_down"} = json_response(conn, 503)
    assert us < 100_000

    {:ok, _lv, html} = live(authed(), "/machine")
    assert html =~ "topic node not running"
    refute Send.on?(@nid)
  end

  test "the session cache sweeps old misses and stays bounded; the address file is a heartbeat", %{dir: dir} do
    t = Pages.Readers.table()
    old = System.monotonic_time(:millisecond) - 60_000
    :ets.insert(t, [{{:nid, "gone"}, nil, old}, {{:nid, "fresh"}, nil, System.monotonic_time(:millisecond)}])
    :ok = Pages.Readers.rescan()
    assert :ets.lookup(t, {:nid, "gone"}) == []
    assert [_] = :ets.lookup(t, {:nid, "fresh"})

    :ets.insert(t, for(i <- 0..Pages.Readers.max_nids(), do: {{:nid, "n#{i}"}, @tid, old}))
    :ok = Pages.Readers.rescan()
    assert :ets.select_count(t, [{{{:nid, :_}, :_, :_}, [], [true]}]) == 0

    file = Pages.address_file(dir)
    assert Pages.published(dir) =~ ":4998"
    File.touch!(file, System.os_time(:second) - 3_600)
    assert Pages.published(dir) == nil
    :ok = Pages.Readers.rescan()
    assert Pages.published(dir) =~ ":4998"
  end

  describe "topic pages" do
    defp topic_rows(title, mgr \\ nil, session \\ "Sess one") do
      Fx.tables(@tid, [
        {"topics", @tid, %{"id" => @tid, "title" => title, "root_session" => mgr}},
        {"sessions", @nid, %{"id" => @nid, "topic" => @tid, "status" => "idle", "title" => session}}
      ])
    end

    test "the topic page of a served topic is served here, its other pages and other topics go to the hub" do
      for path <- ["/t/#{@tid}", "/t/#{@tid}/", "/t/#{@tid}/overview"],
          do: assert(MachineGate.route(path, %{"tid" => @tid}) == :pass, path)

      assert MachineGate.route("/t/#{@tid}/tasks", %{"tid" => @tid}) == {:to, @hub <> "/t/#{@tid}/tasks"}
      assert MachineGate.route("/t/t_other", %{"tid" => "t_other"}) == {:to, @hub <> "/t/t_other"}
    end

    test "the overview renders from the node's tables and the store stays the node's" do
      topic_rows("Machine topic")

      o =
        opens(fn ->
          {:ok, lv, html} = live(authed(), "/t/#{@tid}/overview")
          assert html =~ "Machine topic"
          assert until(fn -> render(lv) =~ "Sess one" end)
        end)

      assert o == [], "SQLite opens in the endpoint's BEAM: #{inspect(o)}"
      # the topic reads go over the node's page verb
      assert {:ok, {:ok, %{topic: %{"title" => "Machine topic"}}}} = Pages.call(@tid, {:topic, :topic, [[]]})
    end

    test "GET /t/:tid opens the manager's session page on the machine" do
      topic_rows("Machine topic", @nid)
      assert redirected_to(get(authed(), "/t/#{@tid}"), 302) == "/n/#{@nid}"
    end

    test "a change in the node reaches the open topic page (hint from the readers, no hub)", %{st: st} do
      topic_rows("Machine topic")
      {:ok, lv, _html} = live(authed(), "/t/#{@tid}/overview")
      assert until(fn -> render(lv) =~ "Sess one" end)
      topic_rows("Machine topic", nil, "Sess renamed")
      Fx.entry(st, @nid, "e2", 2, "poke")
      assert until(fn -> render(lv) =~ "Sess renamed" end)
    end

    test "the topic's node is down: the topic page says so at once", %{cli: cli} do
      stop_supervised!(cli)
      Application.put_env(:polianka, :machine_pages_call_ms, 300)
      on_exit(fn -> Application.delete_env(:polianka, :machine_pages_call_ms) end)
      {us, conn} = :timer.tc(fn -> get(authed(), "/t/#{@tid}/overview") end)
      assert conn.status == 503 and conn.resp_body =~ "not running"
      assert us < 100_000
    end
  end

  describe "hub side" do
    defp hub_store do
      {:ok, db} = Exqlite.Sqlite3.open(":memory:")
      Enum.each(Sql.schema(), &Sql.exec!(db, &1))
      Sql.migrate!(db)
      {:conn, db}
    end

    defp home_seen(st, address) do
      {:ok, w} = Store.want(st, "hub", "page", @tid, topic: @tid, owner: "node:" <> @tid, data: %{})

      {:ok, _} =
        Store.see(st, "node:" <> @tid, "page", @tid,
          state: "ok",
          seen_version: w.version,
          reason: "serving",
          data: %{"address" => address}
        )
    end

    defp hub_get(st, query) do
      Plug.Test.conn(:get, "/t/#{@tid}" <> query)
      |> Map.put(:path_params, %{"tid" => @tid})
      |> HomeRedirect.call(store: st, home?: fn -> false end)
    end

    test "hub -> home; a request the old home sent back is kept; a moved topic follows its new home" do
      st = hub_store()
      home_seen(st, "http://m1:4410")
      assert redirected_to(hub_get(st, ""), 302) == "http://m1:4410/t/#{@tid}"
      refute hub_get(st, "?from_home=m1").halted

      # the topic moved: the new home's node reports its machine's address, the old home's sent-back request goes on
      home_seen(st, "http://m2:4410")
      assert redirected_to(hub_get(st, "?from_home=m1"), 302) == "http://m2:4410/t/#{@tid}?from_home=m1"
    end

    test "a machine serving session pages only gets no topic page: /t stays on the hub" do
      st = hub_store()
      {:ok, w} = Store.want(st, "hub", "page", @tid, topic: @tid, owner: "node:" <> @tid, data: %{})
      data = %{"address" => "http://m1:4410", "scope" => "sessions"}

      {:ok, _} =
        Store.see(st, "node:" <> @tid, "page", @tid,
          state: "ok",
          seen_version: w.version,
          reason: "serving",
          data: data
        )

      refute hub_get(st, "").halted
      assert HomeRedirect.target(st, @tid, "/t/#{@tid}") == nil
      assert HomeRedirect.target(st, @tid, "/n/#{@nid}") == "http://m1:4410/n/#{@nid}"
    end

    test "a machine serving the topic page gets /t/:tid and its overview, the other topic pages stay on the hub" do
      st = hub_store()
      {:ok, w} = Store.want(st, "hub", "page", @tid, topic: @tid, owner: "node:" <> @tid, data: %{})
      data = %{"address" => "http://m1:4410", "scope" => "topic"}

      {:ok, _} =
        Store.see(st, "node:" <> @tid, "page", @tid,
          state: "ok",
          seen_version: w.version,
          reason: "serving",
          data: data
        )

      assert redirected_to(hub_get(st, ""), 302) == "http://m1:4410/t/#{@tid}"
      assert HomeRedirect.target(st, @tid, "/t/#{@tid}/overview?x=1") == "http://m1:4410/t/#{@tid}/overview?x=1"
      assert HomeRedirect.target(st, @tid, "/t/#{@tid}/tasks") == nil
      assert HomeRedirect.target(st, @tid, "/n/#{@nid}") == "http://m1:4410/n/#{@nid}"
    end

    test "a page record with an unknown scope sends nothing to the home" do
      st = hub_store()
      {:ok, w} = Store.want(st, "hub", "page", @tid, topic: @tid, owner: "node:" <> @tid, data: %{})
      data = %{"address" => "http://m1:4410", "scope" => "later"}

      {:ok, _} =
        Store.see(st, "node:" <> @tid, "page", @tid,
          state: "ok",
          seen_version: w.version,
          reason: "serving",
          data: data
        )

      assert HomeRedirect.target(st, @tid, "/n/#{@nid}") == nil
    end
  end
end
