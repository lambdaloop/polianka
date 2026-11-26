defmodule Polianka.EdgeLink.BlobLocalTest do
  @moduledoc "Same-machine blob handoff: core reads the edge's blob file by path, else falls back to `blob_get`."
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, EdgeStore, Locality}
  alias Polianka.EdgeLink.{Core, Client, WS}

  setup ctx do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe-blobloc-#{System.os_time(:nanosecond)}-#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(dir)
    Polianka.Config.put_test(:ext_hosts, %{"tok1" => "edge1"})
    Polianka.Topic.HostAuth.reload()

    {:ok, store} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: :off,
        disk_ms: :off,
        backup_hour: :off,
        lock_wait: 2_000
      )

    core = :"core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)

    {:ok, web} =
      Bandit.start_link(
        plug: {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000]},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    blob_dir = Path.join(dir, "edge-blobs")
    File.mkdir_p!(blob_dir)
    on_exit(fn -> File.rm_rf(dir) end)

    on_exit(fn ->
      Polianka.Config.delete_test(:ext_hosts)
      Polianka.Config.delete_test(:locality)
      Polianka.Topic.HostAuth.reload()
    end)

    Map.merge(ctx, %{store: store, core: core, port: port, dir: dir, blob_dir: blob_dir})
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp raw(port) do
    {:ok, s, _} = WS.connect("ws://127.0.0.1:#{port}/ws/edge")
    s
  end

  defp send_j(s, f), do: :ok = WS.send_frame(s, :text, JSON.encode!(f))

  defp recv_j({mod, sock} = s, ms \\ 5_000, buf \\ "") do
    case WS.decode(buf) do
      {[{:text, d} | _], _, _} ->
        JSON.decode!(d)

      {[{:close, <<code::16, r::binary>>} | _], _, _} ->
        {:closed, code, r}

      _ ->
        case mod.recv(sock, 0, ms) do
          {:ok, d} -> recv_j(s, ms, buf <> d)
          e -> e
        end
    end
  end

  # a hand-driven edge: hello with optional host_id/blob_dir, then wait for welcome
  defp edge(ctx, extra) do
    s = raw(ctx.port)

    send_j(
      s,
      Map.merge(
        %{"t" => "hello", "proto" => Polianka.Protocol.proto_version(), "token" => "tok1", "edge" => "edge1"},
        extra
      )
    )

    assert %{"t" => "welcome"} = recv_j(s)
    s
  end

  defp local_info(ctx), do: %{"host_id" => Locality.host_id(), "blob_dir" => ctx.blob_dir}

  # answer one blob_get from the hand-driven edge with `bytes`
  defp answer_blob_get(s, bytes) do
    assert %{"t" => "blob_get", "ref" => ref, "sha256" => sha} = recv_j(s)
    send_j(s, %{"t" => "blob", "ref" => ref, "sha256" => sha, "data" => Base.encode64(bytes)})
    sha
  end

  test "same machine: core reads the edge's blob file, no blob_get goes over the link", ctx do
    s = edge(ctx, local_info(ctx))
    bytes = :crypto.strong_rand_bytes(300_000)
    %{"sha256" => h} = EdgeStore.blob_put(ctx.blob_dir, bytes)
    assert h == sha(bytes)

    tasks = for _ <- 1..4, do: Task.async(fn -> Core.fetch_blob("edge1", h, core: ctx.core, timeout: 5_000) end)
    assert Enum.all?(Task.await_many(tasks, 10_000), &(&1 == {:ok, h}))
    assert {:ok, ^bytes} = Polianka.Blobs.get(h, store: ctx.store)
    assert {:error, :timeout} = recv_j(s, 300), "no frame was sent to the edge"
  end

  test "same machine, file missing: falls back to blob_get", ctx do
    s = edge(ctx, local_info(ctx))
    bytes = :crypto.strong_rand_bytes(50_000)
    h = sha(bytes)
    t = Task.async(fn -> Core.fetch_blob("edge1", h, core: ctx.core, timeout: 5_000) end)
    assert ^h = answer_blob_get(s, bytes)
    assert {:ok, ^h} = Task.await(t)
    assert {:ok, ^bytes} = Polianka.Blobs.get(h, store: ctx.store)
  end

  test "same machine, file content does not match its hash: falls back to blob_get", ctx do
    s = edge(ctx, local_info(ctx))
    bytes = :crypto.strong_rand_bytes(50_000)
    h = sha(bytes)
    <<a::binary-size(2), rest::binary>> = h
    File.mkdir_p!(Path.join(ctx.blob_dir, a))
    File.write!(Path.join([ctx.blob_dir, a, rest]), "tampered")
    t = Task.async(fn -> Core.fetch_blob("edge1", h, core: ctx.core, timeout: 5_000) end)
    assert ^h = answer_blob_get(s, bytes)
    assert {:ok, ^h} = Task.await(t)
    assert {:ok, ^bytes} = Polianka.Blobs.get(h, store: ctx.store)
  end

  test "another machine's host id: blob_get even though the path exists here", ctx do
    s = edge(ctx, %{"host_id" => "machine:elsewhere", "blob_dir" => ctx.blob_dir})
    bytes = :crypto.strong_rand_bytes(20_000)
    %{"sha256" => h} = EdgeStore.blob_put(ctx.blob_dir, bytes)
    t = Task.async(fn -> Core.fetch_blob("edge1", h, core: ctx.core, timeout: 5_000) end)
    assert ^h = answer_blob_get(s, bytes)
    assert {:ok, ^h} = Task.await(t)
  end

  test "an edge that sends no host id (older edge) keeps using blob_get", ctx do
    s = edge(ctx, %{})
    bytes = :crypto.strong_rand_bytes(20_000)
    %{"sha256" => h} = EdgeStore.blob_put(ctx.blob_dir, bytes)
    t = Task.async(fn -> Core.fetch_blob("edge1", h, core: ctx.core, timeout: 5_000) end)
    assert ^h = answer_blob_get(s, bytes)
    assert {:ok, ^h} = Task.await(t)
  end

  test "forced remote mode: a same-machine edge still gets blob_get", ctx do
    Polianka.Config.put_test(:locality, :remote)
    s = edge(ctx, local_info(ctx))
    bytes = :crypto.strong_rand_bytes(20_000)
    %{"sha256" => h} = EdgeStore.blob_put(ctx.blob_dir, bytes)
    t = Task.async(fn -> Core.fetch_blob("edge1", h, core: ctx.core, timeout: 5_000) end)
    assert ^h = answer_blob_get(s, bytes)
    assert {:ok, ^h} = Task.await(t)
  end

  test "real link client announces its host id and blob dir; local fetch works end to end", ctx do
    name = :"cl_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Client.start_link(
        name: name,
        url: "ws://127.0.0.1:#{ctx.port}/ws/edge",
        token: "tok1",
        edge: "edge1",
        db: Path.join(ctx.dir, "edge.db"),
        ping_ms: 200,
        dead_ms: 1_000,
        backoff_ms: 50,
        backoff_max_ms: 300
      )

    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    wait(fn -> Client.status(name).up end)
    bytes = :crypto.strong_rand_bytes(100_000)
    {:ok, ref} = Client.put_blob(name, bytes)
    h = ref["sha256"]
    info = :sys.get_state(ctx.core).edge_info["edge1"]
    assert info["host_id"] == Locality.host_id()
    assert Locality.blob_dir(info) == Path.expand(Path.join(ctx.dir, "edge-blobs"))
    assert {:ok, ^h} = Core.fetch_blob("edge1", h, core: ctx.core, timeout: 5_000)
    assert {:ok, ^bytes} = Polianka.Blobs.get(h, store: ctx.store)
  end

  @tag :bench
  test "bench: 10 MB blob fetch, same-machine file read vs blob_get over the link", ctx do
    name = :"cl_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Client.start_link(
        name: name,
        url: "ws://127.0.0.1:#{ctx.port}/ws/edge",
        token: "tok1",
        edge: "edge1",
        db: Path.join(ctx.dir, "edge.db"),
        ping_ms: 200,
        dead_ms: 5_000,
        backoff_ms: 50,
        backoff_max_ms: 300
      )

    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    wait(fn -> Client.status(name).up end)

    run = fn mode ->
      Polianka.Config.put_test(:locality, mode)

      for _ <- 1..7 do
        {:ok, %{"sha256" => h}} = Client.put_blob(name, :crypto.strong_rand_bytes(10_000_000))
        {us, {:ok, ^h}} = :timer.tc(fn -> Core.fetch_blob("edge1", h, core: ctx.core, timeout: 30_000) end)
        us / 1000
      end
    end

    med = fn xs -> Enum.at(Enum.sort(xs), div(length(xs), 2)) end
    remote = run.(:remote)
    local = run.(:auto)

    IO.puts(
      "BENCH 10MB fetch ms remote(blob_get)=#{inspect(Enum.map(remote, &Float.round(&1, 1)))} median=#{Float.round(med.(remote), 1)}"
    )

    IO.puts(
      "BENCH 10MB fetch ms local(file)=#{inspect(Enum.map(local, &Float.round(&1, 1)))} median=#{Float.round(med.(local), 1)}"
    )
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
end
