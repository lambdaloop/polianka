defmodule PoliankaWeb.TopicSocketTest do
  use ExUnit.Case, async: false

  alias Polianka.EdgeLink.WS
  alias Polianka.EventStore
  alias Polianka.Topic.HostAuth
  alias Polianka.TopicLink.{Catalog, Hub, Proto}

  setup do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe-ts-#{System.os_time(:nanosecond)}-#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(dir)
    Polianka.Config.put_test(:ext_hosts, %{"tok1" => "host1", "tok2" => "host2"})
    Polianka.Config.put_test(:topic_link_enabled, true)
    HostAuth.reload()

    {:ok, store} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: :off,
        disk_ms: :off,
        backup_hour: :off,
        lock_wait: 2_000
      )

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    hub = :"hub_#{System.unique_integer([:positive])}"
    {:ok, _} = Hub.start_link(name: hub, store: store)
    :ok = Catalog.put(store, "t1", %{"owner" => "topic_node", "home" => "host1", "window_epoch" => 1})

    {:ok, web} =
      Bandit.start_link(
        plug: {PoliankaWeb.TopicSocket, [hub: hub, hello_timeout_ms: 300, idle_ms: 5_000]},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(web)

    on_exit(fn ->
      Polianka.Config.delete_test(:ext_hosts)
      Polianka.Config.delete_test(:topic_link_enabled)
      HostAuth.reload()
      File.rm_rf(dir)
    end)

    %{hub: hub, port: port, store: store}
  end

  defp raw(port) do
    {:ok, {_, sock} = s, rest} = WS.connect("ws://127.0.0.1:#{port}/ws/topic")
    {frames, _, _} = WS.decode(rest)
    Process.put({:q, sock}, Enum.map(frames, &decoded/1))
    s
  end

  defp send_j(s, f), do: :ok = WS.send_frame(s, :text, JSON.encode!(f))

  # frames that arrive in one read are queued for the next call
  defp recv_j({mod, sock} = s) do
    case Process.get({:q, sock}, []) do
      [f | more] ->
        Process.put({:q, sock}, more)
        f

      [] ->
        case mod.recv(sock, 0, 5_000) do
          {:ok, d} ->
            {frames, _, _} = WS.decode(d)
            Process.put({:q, sock}, Enum.map(frames, &decoded/1))
            recv_j(s)

          e ->
            e
        end
    end
  end

  defp decoded({:text, d}), do: JSON.decode!(d)
  defp decoded({:close, <<code::16, r::binary>>}), do: {:closed, code, r}
  defp decoded(other), do: other

  defp hello(extra \\ %{}) do
    %{topic: "t1", home: "host1", window_epoch: 1, node_epoch: 10, token: "tok1", release: "r1"}
    |> Map.merge(extra)
    |> Proto.hello()
  end

  test "flag off passes the connection through", %{port: port} do
    Polianka.Config.put_test(:topic_link_enabled, false)
    assert {:error, _} = WS.connect("ws://127.0.0.1:#{port}/ws/topic")
  end

  test "the first frame must be a hello, a bad frame closes 4000", %{port: port} do
    s = raw(port)
    send_j(s, %{"t" => "status", "topic" => "t1"})
    assert {:closed, 4000, "hello_required"} = recv_j(s)

    s = raw(port)
    :ok = WS.send_frame(s, :text, "not json")
    assert {:closed, 4000, "bad_frame"} = recv_j(s)
  end

  test "no hello within the timeout closes 1001", %{port: port} do
    assert {:closed, 1001, "hello_timeout"} = recv_j(raw(port))
  end

  test "token must belong to the hello's home, else 4002", %{port: port} do
    s = raw(port)
    send_j(s, hello(%{token: "nope"}))
    assert {:closed, 4002, "auth"} = recv_j(s)

    s = raw(port)
    send_j(s, hello(%{token: "tok2"}))
    assert {:closed, 4002, "auth"} = recv_j(s)

    s = raw(port)
    send_j(s, hello() |> Map.delete("token"))
    assert {:closed, 4002, "auth"} = recv_j(s)
  end

  test "a good hello gets a welcome, proto N and N-1 both work", %{port: port, hub: hub} do
    v = Proto.proto_version()

    for p <- [v, v - 1], p >= 1 do
      s = raw(port)
      send_j(s, Map.put(hello(%{node_epoch: 10 + p}), "proto", p))
      assert %{"t" => "welcome", "topic" => "t1"} = recv_j(s)
      Polianka.TestWait.until(fn -> Hub.link(hub, "t1") |> is_map() end)
    end
  end

  test "an unsupported proto gets nack proto, then 4003", %{port: port} do
    s = raw(port)
    send_j(s, Map.put(hello(), "proto", Proto.proto_version() + 5))
    assert %{"t" => "nack", "reason" => "proto", "text" => "update: rerun pjcode"} = recv_j(s)
    assert {:closed, 4003, "proto_unsupported"} = recv_j(s)
  end

  test "another home gets nack not_home, then 4004", %{port: port, store: store} do
    :ok = Catalog.put(store, "t2", %{"owner" => "topic_node", "home" => "host2", "window_epoch" => 1})
    s = raw(port)
    send_j(s, hello(%{topic: "t2"}))
    assert %{"t" => "nack", "reason" => "not_home"} = recv_j(s)
    assert {:closed, 4004, "not_home"} = recv_j(s)
  end

  test "a newer node epoch supersedes the older connection with 4001", %{port: port} do
    a = raw(port)
    send_j(a, hello(%{node_epoch: 10}))
    assert %{"t" => "welcome"} = recv_j(a)

    b = raw(port)
    send_j(b, hello(%{node_epoch: 11}))
    assert %{"t" => "welcome"} = recv_j(b)
    assert {:closed, 4001, "superseded"} = recv_j(a)
  end

  test "the welcome says the hub takes live frames, and a live frame reaches the page's PubSub topic", %{port: port} do
    Phoenix.PubSub.subscribe(Polianka.PubSub, "node:s9")
    s = raw(port)
    send_j(s, hello())
    assert %{"t" => "welcome", "live" => true} = recv_j(s)

    ev = %{"ev" => "text_delta", "text" => "hel"}
    send_j(s, Proto.live("s9", ev))
    assert_receive {:stream, "s9", ^ev}, 1_000

    # a malformed live frame closes the link like any bad frame
    send_j(s, %{"t" => "live", "sid" => 5, "ev" => %{}})
    assert {:closed, 4000, "bad_frame"} = recv_j(s)
  end

  test "a blob from the node is kept in the hub's store and acked, a bad one is acked and dropped", %{
    port: port,
    store: store
  } do
    Polianka.Config.put_test(:test_blob_store, store)
    on_exit(fn -> Polianka.Config.delete_test(:test_blob_store) end)
    s = raw(port)
    send_j(s, hello())
    assert %{"t" => "welcome", "blobs" => true} = recv_j(s)

    sha = Base.encode16(:crypto.hash(:sha256, "png bytes"), case: :lower)
    send_j(s, Map.put(Proto.blob_put(sha), "data", Base.encode64("png bytes")))
    assert %{"t" => "ack", "ids" => ["blob:" <> ^sha]} = recv_j(s)
    assert {:ok, "png bytes"} = Polianka.Blobs.get(sha, store: store)

    bad = String.duplicate("0", 64)
    send_j(s, Map.put(Proto.blob_put(bad), "data", Base.encode64("other")))
    assert %{"t" => "ack", "ids" => ["blob:" <> ^bad]} = recv_j(s)
    refute Polianka.Blobs.exists?(bad, store: store)
  end

  test "events flow through the socket and are acked", %{port: port, store: store} do
    s = raw(port)
    send_j(s, hello())
    assert %{"t" => "welcome"} = recv_j(s)

    ev = %{"id" => "e1", "topic" => "t1", "seq" => 1, "node" => "n", "ts" => 1, "type" => "note", "payload" => %{}}
    send_j(s, Proto.events("t1", 1, [ev]))
    assert %{"t" => "ack", "upto_seq" => 1} = recv_j(s)
    assert EventStore.Reader.last_seq(store, "t1") == 1
  end
end
