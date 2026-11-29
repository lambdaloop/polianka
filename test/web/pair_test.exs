defmodule PoliankaWeb.PairTest do
  use ExUnit.Case, async: false
  import Plug.Test
  alias PoliankaWeb.ExtHttp.HostStore
  alias PoliankaWeb.{Fixtures, PairController}

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_pair")
    Application.put_env(:polianka, HostStore, path: Path.join(dir, "ext_hosts.db"))
    HostStore.reset_rate_limits()

    on_exit(fn ->
      Application.delete_env(:polianka, HostStore)
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  defp ext(path, body) do
    c = conn(:post, path, JSON.encode!(body)) |> Plug.Conn.put_req_header("content-type", "application/json")
    c = Plug.Parsers.call(c, Plug.Parsers.init(parsers: [:json], json_decoder: JSON))
    c = PoliankaWeb.Router.call(c, PoliankaWeb.Router.init([]))
    {c.status, JSON.decode!(c.resp_body)}
  end

  defp web(method, action, params) do
    c =
      conn(method, "/pair", params)
      |> init_test_session(%{user: "lev"})
      |> Plug.Conn.fetch_query_params()

    PairController.call(c, PairController.init(action))
  end

  defp start(alias \\ "laptop"),
    do: ext("/api/pair/start", %{"host_alias" => alias, "hostname" => "lap.local"}) |> elem(1)

  defp poll(s), do: ext("/api/pair/poll", %{"pair_id" => s["pair_id"], "poll_secret" => s["poll_secret"]})

  test "pairing starts are counted in ETS, not in a :persistent_term rewritten per request" do
    before = :persistent_term.get({HostStore, :starts}, :none)
    start()
    assert :persistent_term.get({HostStore, :starts}, :none) == before
    assert :ets.info(:polianka_pair_starts, :size) >= 1
  end

  test "B139: concurrent polls of an approved pairing hand out exactly one token" do
    s = start()
    web(:post, :approve, %{"code" => s["code"]})

    replies =
      1..8
      |> Task.async_stream(fn _ -> poll(s) end, max_concurrency: 8, timeout: 30_000)
      |> Enum.map(fn {:ok, {200, r}} -> r end)

    assert [%{"token" => tok}] = Enum.filter(replies, &Map.has_key?(&1, "token"))
    assert HostStore.check(tok) == {:ok, "laptop"}
    assert Enum.all?(replies, &(&1["state"] == "claimed"))
  end

  test "approve_url points at the /pair/<code> page" do
    s = start()
    assert s["approve_url"] =~ ~r{/pair/#{s["code"]}$}
  end

  test "request -> page shows host, machine, scope -> approve -> host claims a working token" do
    s = start()
    c = web(:get, :show, %{"code" => s["code"]})
    assert c.status == 200

    for want <- [s["code"], "laptop", "lap.local", "scope", "Approve", "Deny", "core.css", "viewport"],
        do: assert(c.resp_body =~ want)

    assert c.resp_body =~ "pair-match"

    c = web(:post, :approve, %{"code" => s["code"]})
    assert c.status == 302 and Plug.Conn.get_resp_header(c, "location") == ["/pair/#{s["code"]}?done=approved"]
    assert %{"decided_via" => "web:lev", "state" => "approved"} = HostStore.find(s["code"])

    assert {200, %{"state" => "claimed", "token" => tok, "host_alias" => "laptop"}} = poll(s)
    assert HostStore.check(tok) == {:ok, "laptop"}
    assert web(:get, :show, %{"code" => s["code"]}).resp_body =~ "is claimed"
  end

  test "deny: host sees denied, never gets a token; deciding twice is a 409" do
    s = start()
    c = web(:post, :deny, %{"code" => s["code"]})
    assert c.status == 302
    assert {200, %{"state" => "denied"} = r} = poll(s)
    refute Map.has_key?(r, "token")
    c = web(:post, :approve, %{"code" => s["code"]})
    assert c.status == 409 and c.resp_body =~ "denied"
  end

  test "expired request can't be approved; unknown code says so", %{dir: dir} do
    s = start()
    {:ok, db} = Exqlite.Sqlite3.open(Path.join(dir, "ext_hosts.db"))
    :ok = Exqlite.Sqlite3.execute(db, "UPDATE pairings SET expires_at = '2000-01-01T00:00:00Z'")
    Exqlite.Sqlite3.close(db)

    assert {200, %{"state" => "expired"}} = poll(s)
    c = web(:post, :approve, %{"code" => s["code"]})
    assert c.status == 409 and c.resp_body =~ "expired"
    assert web(:get, :show, %{"code" => "ZZZZ-9999"}).resp_body =~ "No pairing request"
    assert web(:get, :index, %{}).resp_body =~ "No pending pairing requests"
  end
end
