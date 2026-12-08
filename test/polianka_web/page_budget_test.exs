defmodule PoliankaWeb.PageBudgetTest do
  @moduledoc """
  Spec c15 page budgets (lane L2), on a synthetic homed topic of 50,000 records and 20 sessions, timed on the real
  machine path: the topic's node (`Polianka.MachineNodeFx`: its event store owns `topic.db`, its `cli.sock` answers)
  and the machine pages endpoint (`Polianka.Machine.Pages`, `PoliankaWeb.HomeEndpoint`), whose every read and send
  goes over that socket.

    * first paint of a session page (`GET /n/:nid` on the machine endpoint, LiveView mount) p95 < 300 ms
    * a new record on screen < 250 ms after it is stored (an open LiveView page; the readers' hint, the page's
      pull and push)
    * a send acknowledged < 100 ms (the composer's submit on the page: its `message` record written into topic.db)
    * every page read (`GET /home/api/read/:fun`) < 50 ms
    * every topic page read (`PoliankaWeb.Read.Select`: topic, manager, feed, table, overview, over the node's
      `page` verb) < 50 ms, with 10,000 topic events and 2,000 posts; the topic page's first paint p95 < 300 ms
  """
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Polianka.EventStore.Sql
  alias Polianka.Machine.Pages
  alias Polianka.MachineNodeFx, as: Fx

  @moduletag :budget
  @endpoint PoliankaWeb.HomeEndpoint
  @tid "t_budget"
  @records 50_000
  @sessions 20
  @events 10_000
  @posts 2_000

  @doc false
  # the tailnet login `tailscale serve` would put on the request (`PoliankaWeb.TailscaleWhois`)
  def whois(conn), do: if(Plug.Conn.get_req_header(conn, "x-test-login") == [], do: "lili@tailnet", else: nil)

  setup_all do
    Application.put_env(:polianka, :tailscale_whois, {__MODULE__, :whois})
    Application.put_env(:polianka, :page_allowed_logins, ["lili@tailnet"])
    dir = Path.join(System.tmp_dir!(), "page_budget_#{System.unique_integer([:positive])}")
    node = Fx.start(dir, @tid, &seed/1)
    st = node.store

    Fx.tables(
      @tid,
      for(
        k <- 0..(@sessions - 1),
        do: {"sessions", nid(k), %{"id" => nid(k), "topic" => @tid, "status" => "idle", "title" => "S#{k}"}}
      ) ++
        [{"topics", @tid, %{"id" => @tid, "title" => "Budget topic", "root_session" => nid(0)}}] ++
        for(i <- 1..@posts, do: {"posts", "p#{i}", post(i)})
    )

    prev = Application.get_env(:polianka, PoliankaWeb.HomeEndpoint)
    Application.put_env(:polianka, PoliankaWeb.HomeEndpoint, secret_key_base: String.duplicate("k", 64))
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    start_supervised!({Pages, topics_dir: dir, host: "m1", server: false, port: 4999})

    on_exit(fn ->
      Application.delete_env(:polianka, :tailscale_whois)
      Application.delete_env(:polianka, :page_allowed_logins)

      if prev,
        do: Application.put_env(:polianka, PoliankaWeb.HomeEndpoint, prev),
        else: Application.delete_env(:polianka, PoliankaWeb.HomeEndpoint)

      File.rm_rf(dir)
    end)

    %{st: st}
  end

  # the topic.db the node opens: 50k transcript entries over 20 sessions
  defp seed(db) do
    Sql.exec!(db, "BEGIN")
    for i <- 1..@records, do: Fx.seed_entry(db, nid(rem(i, @sessions)), "e#{i}", i, "m#{i}")

    # the topic's own events: posts with takeaways (the sessions' last update) and spawns (the overview)
    q =
      "INSERT INTO events (id, topic, seq, node, ts, received_at, type, class, takeaway, origin, v, payload) " <>
        "VALUES (?1, ?2, ?3, ?4, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z', ?5, 'fact', ?6, 'test', 1, ?7)"

    for i <- 1..@events do
      {type, take} = if rem(i, 50) == 0, do: {"session.spawned", nil}, else: {"post.created", "take #{i}"}
      payload = JSON.encode!(%{"session" => %{"id" => nid(rem(i, @sessions))}, "spawn" => %{"task" => "t#{i}"}})
      {:ok, _} = Sql.all(db, q, ["ev#{i}", @tid, i, nid(rem(i, @sessions)), type, take, payload])
    end

    Sql.exec!(db, "COMMIT")
  end

  defp post(i) do
    ts = "2026-01-01T00:#{String.pad_leading("#{div(i, 60)}", 2, "0")}:#{String.pad_leading("#{rem(i, 60)}", 2, "0")}Z"
    %{"id" => "p#{i}", "topic" => @tid, "node" => nid(rem(i, @sessions)), "created_at" => ts, "event_rowid" => i}
  end

  defp nid(k), do: "n_b#{k}"

  defp p95(us), do: us |> Enum.sort() |> Enum.at(max(div(length(us) * 95, 100) - 1, 0))
  defp ms(us), do: Float.round(us / 1000, 1)
  defp authed, do: build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})

  test "the machine serves the homed topic" do
    assert Pages.serves?(@tid)
    assert Pages.topic_of(nid(3)) == @tid
  end

  test "the read API checks the tailnet login and refuses a session it does not serve" do
    conn = authed() |> Plug.Conn.put_req_header("x-test-login", "none") |> get("/home/api/read/node?nid=#{nid(1)}")
    assert conn.status == 403
    assert %{"error" => "not_home"} = json_response(get(authed(), "/home/api/read/node?nid=n_elsewhere"), 404)
    assert json_response(get(authed(), "/home/api/read/topics?nid=#{nid(1)}"), 404)
  end

  test "every page read under 50 ms" do
    reads =
      for k <- 1..60, fun <- ["node", "transcript", "open_asks"] do
        before = if rem(k, 2) == 0, do: "", else: "#{20_000 + k * 100}"
        path = "/home/api/read/#{fun}?nid=#{nid(rem(k, @sessions))}&limit=100&before=#{before}"
        {us, conn} = :timer.tc(fn -> get(authed(), path) end)
        assert %{"result" => _, "seq" => s} = json_response(conn, 200), "#{path}: #{conn.resp_body}"
        assert is_integer(s)
        us
      end

    report("page read", reads)
    assert p95(reads) < 50_000, "page read p95 #{ms(p95(reads))} ms"
  end

  test "every topic page read under 50 ms" do
    sel = PoliankaWeb.Read.Select

    reads =
      for k <- 1..40,
          {fun, args} <- [
            {:topic, [@tid, []]},
            {:manager, [@tid, []]},
            {:feed, [@tid, [before: nil, limit: 50]]},
            {:table, [@tid, "posts", []]},
            {:overview, [@tid, []]}
          ] do
        {us, r} = :timer.tc(fn -> apply(sel, fun, args) end)
        assert {:ok, v} = r, "#{fun}: #{inspect(r, limit: 5)}"
        if fun == :topic and k == 1, do: assert(Enum.any?(v.sessions, &(&1["last_update"] =~ "take")))
        if fun == :feed and k == 1, do: assert(length(v.items) == 50 and is_binary(v.cursor))
        if fun == :overview and k == 1, do: assert(map_size(v.spawns) > 0)
        us
      end

    report("topic page read", reads)
    assert p95(reads) < 50_000, "topic page read p95 #{ms(p95(reads))} ms"
  end

  test "topic page first paint p95 under 300 ms" do
    paints =
      for _ <- 1..20 do
        {us, {:ok, _lv, html}} = :timer.tc(fn -> live(authed(), "/t/#{@tid}/overview") end)
        assert html =~ "Budget topic"
        us
      end

    report("topic first paint", paints)
    assert p95(paints) < 300_000, "topic first paint p95 #{ms(p95(paints))} ms"
  end

  test "session page first paint p95 under 300 ms" do
    paints =
      for k <- 1..(@sessions * 2) do
        j = rem(k, @sessions)
        {us, {:ok, _lv, html}} = :timer.tc(fn -> live(authed(), "/n/#{nid(j)}") end)
        # the session's newest entry (read by the node, over its socket) is painted
        assert html =~ "m#{@records - @sessions + if(j == 0, do: @sessions, else: j)}"
        us
      end

    report("first paint", paints)
    assert p95(paints) < 300_000, "first paint p95 #{ms(p95(paints))} ms"
  end

  test "a new record is on screen under 250 ms after it is stored", %{st: st} do
    n = nid(1)
    {:ok, lv, _} = live(authed(), "/n/#{n}")

    lags =
      for k <- 1..20 do
        Fx.entry(st, n, "new#{k}", 100_000 + k, "m#{100_000 + k}")
        stored = System.monotonic_time(:microsecond)
        # the open page's own push: the readers' hint, the page's pull through the node, the diff
        assert until(fn -> render(lv) =~ "m#{100_000 + k}" end), "new#{k} never shown"
        System.monotonic_time(:microsecond) - stored
      end

    report("new record", lags)
    assert p95(lags) < 250_000, "new record p95 #{ms(p95(lags))} ms"
  end

  test "a send is acknowledged under 100 ms", %{st: st} do
    n = nid(2)
    {:ok, lv, _} = live(authed(), "/n/#{n}")
    before = sent(st)

    acks =
      for k <- 1..40 do
        # the composer's submit: the page's send event, its `message` record written by the node
        f = form(lv, "#composer-#{n}", %{"text" => "hi #{k}"})
        {us, _} = :timer.tc(fn -> render_submit(f, %{"idem" => "i-b#{k}"}) end)
        us
      end

    assert sent(st) - before == 40
    report("send ack", acks)
    assert p95(acks) < 100_000, "send ack p95 #{ms(p95(acks))} ms"
  end

  defp sent(st), do: st |> Polianka.Records.Store.list() |> Enum.count(&(&1.kind == "message"))

  defp until(fun, left \\ 1_000) do
    cond do
      fun.() -> true
      left == 0 -> false
      true -> Process.sleep(2) && until(fun, left - 1)
    end
  end

  defp report(what, us), do: IO.puts("budget #{what}: p95 #{ms(p95(us))} ms (n=#{length(us)})")
end
