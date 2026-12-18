defmodule PoliankaWeb.TopicOwnerApiTest do
  # GET /api/topic_owner: a machine with no hub of its own asks the hub which node holds a topic name
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.TopicLink.Catalog
  alias PoliankaWeb.ExtHttp.HostStore
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_topic_owner")
    Application.put_env(:polianka, HostStore, path: Path.join(dir, "ext_hosts.db"))
    HostStore.reset_rate_limits()
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    store = :"topic_owner_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {EventStore, path: Path.join(dir, "o.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off},
      id: store
    )

    Polianka.Config.put_test(:test_topic_link_owner, enabled: true, store: store)

    on_exit(fn ->
      Application.delete_env(:polianka, HostStore)
      File.rm_rf(dir)
    end)

    %{store: store, token: HostStore.add_host("box", "box.local")}
  end

  defp get(query, token) do
    c = Plug.Test.conn(:get, "/api/topic_owner?" <> URI.encode_query(query))
    c = if token, do: Plug.Conn.put_req_header(c, "authorization", "Bearer " <> token), else: c
    c = Plug.Parsers.call(c, Plug.Parsers.init(parsers: [:json], json_decoder: JSON))
    c = PoliankaWeb.Router.call(c, PoliankaWeb.Router.init([]))
    {c.status, JSON.decode!(c.resp_body)}
  end

  @q %{"slug" => "alpha", "cwd" => "/work"}

  test "needs a host token" do
    assert {401, %{"error" => "auth"}} = get(@q, nil)
    assert {401, %{"error" => "auth"}} = get(@q, "plk_wrong")
  end

  test "a name no node holds is none", %{token: t} do
    assert {200, %{"owner" => "none"}} = get(@q, t)
  end

  test "a node topic is found by name and folder, and by name in another folder", %{store: s, token: t} do
    :ok = Catalog.put(s, "t1", Catalog.moved_row("m1", 1, "alpha", "/work"))
    :ok = Catalog.put(s, "t2", Catalog.moved_row("m2", 1, "beta", "/work"))

    assert {200, %{"owner" => "topic_node", "topic" => "t1", "home" => "m1", "slug" => "alpha"}} = get(@q, t)

    assert {200, %{"owner" => "topic_node", "topic" => "t1", "home" => "m1"}} =
             get(%{"slug" => "alpha", "cwd" => "/elsewhere"}, t)

    assert {200, %{"owner" => "none"}} = get(%{"slug" => "gamma", "cwd" => "/work"}, t)
  end

  test "a name two node topics share is several", %{store: s, token: t} do
    :ok = Catalog.put(s, "t1", Catalog.moved_row("m1", 1, "alpha", "/a"))
    :ok = Catalog.put(s, "t2", Catalog.moved_row("m2", 1, "alpha", "/b"))
    assert {409, %{"error" => "several", "topics" => topics}} = get(%{"slug" => "alpha", "cwd" => "/c"}, t)
    assert Enum.sort(topics) == ["t1", "t2"]
  end

  test "a bad slug or folder is refused", %{token: t} do
    assert {400, %{"error" => "invalid_args"}} = get(%{"slug" => "Bad Name", "cwd" => "/work"}, t)
    assert {400, %{"error" => "invalid_args"}} = get(%{"slug" => "alpha", "cwd" => "rel/dir"}, t)
    assert {400, %{"error" => "invalid_args"}} = get(%{"slug" => "alpha"}, t)
  end
end
