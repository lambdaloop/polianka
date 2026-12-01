defmodule Polianka.Topic.ServerOffloadTest do
  @moduledoc """
  Store IO and slow reads never run inside the Topic.Server process: while one call waits on a slow store the server
  still answers `info`, and the slow call itself still gets its answer (read-your-writes) once the store is done.
  """
  use ExUnit.Case, async: false

  alias Polianka.TestWait
  alias Polianka.Topic

  defmodule SlowStore do
    @moduledoc "Polianka.EventStore with a delay (persistent_term {SlowStore, fun} => ms or :kill/:fail) on three calls."
    defdelegate checkpoint_get(n, k), to: Polianka.EventStore
    defdelegate checkpoint_put(n, k, s, t), to: Polianka.EventStore
    defdelegate read(n, t, a, l), to: Polianka.EventStore
    defdelegate append_with_entities(n, t, e, r, to), to: Polianka.EventStore
    defdelegate entity_put_many(n, w), to: Polianka.EventStore

    def meta_get(n, k), do: gate(:meta_get, fn -> Polianka.EventStore.meta_get(n, k) end)
    def meta_put(n, k, v), do: gate(:meta_put, fn -> Polianka.EventStore.meta_put(n, k, v) end)
    def append(n, t, e, to), do: gate(:append, fn -> Polianka.EventStore.append(n, t, e, to) end)

    defp gate(fun, f) do
      with pid when is_pid(pid) <- :persistent_term.get({__MODULE__, :notify}, nil), do: send(pid, {:in_store, fun})

      case :persistent_term.get({__MODULE__, fun}, 0) do
        ms when is_integer(ms) -> Process.sleep(ms) && f.()
        :fail -> {:error, :boom}
        :kill -> Process.exit(self(), :kill)
      end
    end
  end

  defmodule SlowProj do
    @moduledoc "rows/2 takes a while, like a projection read of a big table"
    def rows(proj, table) do
      with pid when is_pid(pid) <- :persistent_term.get({__MODULE__, :notify}, nil), do: send(pid, {:in_rows, table})
      Process.sleep(:persistent_term.get({__MODULE__, :ms}, 0))
      Polianka.Projection.rows(proj, table)
    end
  end

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    dir = Path.join(System.tmp_dir!(), "pe_offload_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: :offload_store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    old = Application.get_env(:polianka, Polianka.Topic)

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: :offload_store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, old) end)
    :ok
  end

  setup ctx do
    topic = "t_off_#{ctx.test |> to_string() |> :erlang.md5() |> Base.encode16(case: :lower) |> binary_part(0, 10)}"
    {:ok, _} = Topic.ensure_started(topic)
    pid = Topic.whereis(topic)
    :sys.replace_state(pid, fn st -> %{st | store: SlowStore} end)

    on_exit(fn ->
      for f <- [:meta_get, :meta_put, :append], do: :persistent_term.erase({SlowStore, f})
      :persistent_term.erase({SlowStore, :notify})
      :persistent_term.erase({SlowProj, :ms})
      :persistent_term.erase({SlowProj, :notify})
    end)

    {:ok, topic: topic, pid: pid}
  end

  defp slow(fun, v), do: :persistent_term.put({SlowStore, fun}, v)

  defp hello(n), do: %{"type" => "topic.hello", "payload" => %{"host" => "edge-#{n}"}}

  defp stored(topic) do
    {:ok, l} = Polianka.EventStore.read(:offload_store, topic, 0, 10_000)
    l
  end

  # the call that waits on the store, then a call that must not
  defp info_within(topic, ms) do
    t0 = System.monotonic_time(:millisecond)
    assert {:ok, info} = Topic.info(topic, 5_000)
    took = System.monotonic_time(:millisecond) - t0
    assert took < ms, "info took #{took} ms while the store was slow"
    info
  end

  test "mark_seen: a slow store does not stall the topic, and the mark is stored when the call returns", ctx do
    slow(:meta_put, 800)
    :persistent_term.put({SlowStore, :notify}, self())
    call = Task.async(fn -> Topic.call(ctx.topic, {:mark_seen, "s_root"}, 5_000) end)
    assert_receive {:in_store, :meta_get}, 2_000
    info_within(ctx.topic, 300)
    assert {:ok, %{"prev" => nil, "seen" => s}} = Task.await(call, 5_000)
    assert {:ok, ^s} = Polianka.EventStore.meta_get(:offload_store, "seen:node:s_root") |> unwrap_int()
  end

  defp unwrap_int({:ok, v}) when is_binary(v), do: {:ok, String.to_integer(v)}
  defp unwrap_int({:ok, v}), do: {:ok, v}

  test "a query that reads a big table runs off-process: the topic answers while it works", ctx do
    :sys.replace_state(ctx.pid, fn st -> %{st | proj_mod: SlowProj} end)
    :persistent_term.put({SlowProj, :ms}, 800)
    :persistent_term.put({SlowProj, :notify}, self())
    call = Task.async(fn -> Topic.call(ctx.topic, {:query, "message_status", %{}}, 5_000) end)
    assert_receive {:in_rows, "message_status"}, 2_000
    info_within(ctx.topic, 300)
    assert {:ok, %{"message_status" => []}} = Task.await(call, 5_000)
    # a bad argument is still an error answer, not a crash of the server or the caller
    assert {:error, "invalid_args"} = Topic.call(ctx.topic, {:query, "inbox", "not a map"}, 5_000)
    assert {:error, "not_supported"} = Topic.call(ctx.topic, {:query, "nope", %{}}, 5_000)
  end

  test "commands query answers from a snapshot of the queue", ctx do
    {:ok, _} =
      Topic.call(
        ctx.topic,
        {:command, %{"node" => "s1", "op" => "rpc", "args" => %{"rpc" => %{"type" => "prompt", "message" => "hi"}}}},
        5_000
      )

    assert {:ok, %{"commands" => [%{"node" => "s1"}]}} =
             Topic.call(ctx.topic, {:query, "commands", %{"node" => "s1", "status" => ["all"]}}, 5_000)
  end

  test "append: a slow store does not stall the topic, the caller gets its seqs and the event is folded", ctx do
    slow(:append, 800)
    :persistent_term.put({SlowStore, :notify}, self())
    call = Task.async(fn -> Topic.append(ctx.topic, [hello(1)], 5_000) end)
    assert_receive {:in_store, :append}, 2_000
    assert %{seq: 0} = info_within(ctx.topic, 300)
    assert {:ok, [seq]} = Task.await(call, 5_000)
    assert %{seq: ^seq} = info_within(ctx.topic, 300)
    assert %{host: "edge-1"} = :sys.get_state(ctx.pid)
    assert [%{"seq" => ^seq}] = stored(ctx.topic)
  end

  test "append: concurrent callers each get their own seq and every event is folded once", ctx do
    slow(:append, 300)
    calls = for n <- 1..4, do: Task.async(fn -> Topic.append(ctx.topic, [hello(n)], 5_000) end)
    seqs = for c <- calls, do: Task.await(c, 5_000)
    assert Enum.sort(seqs) == [{:ok, [1]}, {:ok, [2]}, {:ok, [3]}, {:ok, [4]}]
    TestWait.until(fn -> match?({:ok, %{seq: 4}}, Topic.info(ctx.topic)) end)
    assert length(stored(ctx.topic)) == 4
    assert map_size(:sys.get_state(ctx.pid).appends) == 0
  end

  test "append: a store error is the caller's error and the topic goes on", ctx do
    slow(:append, :fail)
    assert {:error, _} = Topic.append(ctx.topic, [hello(1)], 5_000)
    slow(:append, 0)
    assert %{seq: 0} = info_within(ctx.topic, 300)
    assert {:ok, [1]} = Topic.append(ctx.topic, [hello(2)], 5_000)
  end

  test "append: a task that dies answers its caller with an error, not a timeout", ctx do
    slow(:append, :kill)
    assert {:error, _} = Topic.append(ctx.topic, [hello(1)], 5_000)
    assert map_size(:sys.get_state(ctx.pid).appends) == 0
    slow(:append, 0)
    assert {:ok, [1]} = Topic.append(ctx.topic, [hello(2)], 5_000)
  end

  test "an idle stop waits for an append that is still in flight", ctx do
    slow(:append, 600)
    :persistent_term.put({SlowStore, :notify}, self())
    call = Task.async(fn -> Topic.append(ctx.topic, [hello(1)], 5_000) end)
    assert_receive {:in_store, :append}, 2_000
    assert {:reply, {:busy, holders}, _} = Polianka.Topic.Idle.server_stop(:sys.get_state(ctx.pid))
    assert :append_in_flight in holders
    assert {:ok, [_]} = Task.await(call, 5_000)
  end
end
