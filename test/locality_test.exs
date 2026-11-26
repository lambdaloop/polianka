defmodule Polianka.LocalityTest do
  @moduledoc "The local-or-remote switch: same-node shortcuts in auto mode, the edge link when forced remote."
  use ExUnit.Case, async: false
  alias Polianka.{Locality, Topic}
  alias Polianka.EdgeLink.{Core, Client}

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_locality_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :locality_topic_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    on_exit(fn -> File.rm_rf(dir) end)
    %{store: store, dir: dir}
  end

  setup do
    on_exit(fn -> Polianka.Config.delete_test(:locality) end)
    :ok
  end

  defp topic do
    {:ok, r} =
      Topic.create("Locality #{System.unique_integer([:positive])}",
        host: "edge-a",
        command: fn _, _, _ -> {:ok, "pending"} end
      )

    r
  end

  # core link endpoint + a link client for edge1, both in this node
  defp link(ctx) do
    Polianka.Config.put_test(:ext_hosts, %{"tok1" => "edge1"})
    Polianka.Topic.HostAuth.reload()
    core = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: Process.whereis(ctx.store))

    {:ok, web} =
      Bandit.start_link(
        plug: {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000]},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    name = :"cl_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Client.start_link(
        name: name,
        url: "ws://127.0.0.1:#{port}/ws/edge",
        token: "tok1",
        edge: "edge1",
        db: Path.join(ctx.dir, "edge-#{name}.db"),
        ping_ms: 200,
        dead_ms: 1_000,
        backoff_ms: 50,
        backoff_max_ms: 300
      )

    Process.unlink(pid)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
      Polianka.Config.delete_test(:ext_hosts)
      Polianka.Topic.HostAuth.reload()
    end)

    wait(fn -> Client.status(name).up end)
    name
  end

  defp wait(f, ms \\ 10_000) do
    cond do
      f.() ->
        :ok

      ms <= 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(20)
        wait(f, ms - 20)
    end
  end

  test "auto mode: cross-role checks follow the process table" do
    assert Locality.mode() == :auto
    assert Locality.local?(Polianka.PubSub, cross: true)
    assert Locality.core_pubsub?()
    assert Locality.core_local?()
    refute Locality.local?(:no_such_server_here)
    refute Locality.local?(nil)
  end

  test "forced remote: cross-role checks say no, same-role checks are unchanged" do
    Polianka.Config.put_test(:locality, :remote)
    refute Locality.local?(Polianka.PubSub, cross: true)
    refute Locality.core_pubsub?()
    refute Locality.core_local?()
    assert Locality.pubsub?()
    assert Locality.local?(Polianka.PubSub)
    assert Locality.root_server("t_any", cross: true) == nil
  end

  test "host id is stable and blob_dir needs the same host id and an absolute dir" do
    h = Locality.host_id()
    assert is_binary(h) and h != ""
    assert h == Locality.host_id()
    assert Locality.blob_dir(%{"host_id" => h, "blob_dir" => "/tmp/x"}) == "/tmp/x"
    assert Locality.blob_dir(%{"host_id" => "machine:other", "blob_dir" => "/tmp/x"}) == nil
    assert Locality.blob_dir(%{"host_id" => h, "blob_dir" => "rel/dir"}) == nil
    assert Locality.blob_dir(%{}) == nil
    assert Locality.blob_dir(nil) == nil
    Polianka.Config.put_test(:locality, :remote)
    assert Locality.blob_dir(%{"host_id" => h, "blob_dir" => "/tmp/x"}) == nil
  end

  test "auto mode: topic rows are read from the topic directly" do
    %{topic: t, manager: m} = topic()
    assert {:ok, rows} = Locality.topic_rows(t, "sessions", client: :no_link_client)
    assert Enum.any?(rows, &(&1["id"] == m))
  end

  test "forced remote: topic rows come over the edge link and match the direct read", ctx do
    %{topic: t, manager: m} = topic()
    {:ok, direct} = Locality.topic_rows(t, "sessions")
    cl = link(ctx)
    Polianka.Config.put_test(:locality, :remote)
    assert {:ok, rows} = Locality.topic_rows(t, "sessions", client: cl)
    assert Enum.any?(rows, &(&1["id"] == m))
    assert Enum.map(rows, & &1["id"]) |> Enum.sort() == Enum.map(direct, & &1["id"]) |> Enum.sort()
    assert {:error, {:core, text}} = Locality.topic_rows(t, nil, client: cl)
    assert text =~ "needs topic"
  end

  test "forced remote without a link: a clear error, no crash" do
    Polianka.Config.put_test(:locality, :remote)
    assert {:error, :no_link} = Locality.topic_rows("t_x", "sessions", client: :no_link_client)
  end
end
