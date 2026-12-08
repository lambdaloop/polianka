defmodule Polianka.Topic.IdemDedupeTest do
  use ExUnit.Case, async: false

  alias Polianka.Topic

  # the web composer's server hop: Topic.command returns after one durable commit, and the native
  # sender (EdgeCore.command) is invoked right behind it, not after a poll
  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.get_env("LAT_DIR") || System.tmp_dir!(), "pe_idem_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :idem_dedupe_store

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
    :ok
  end

  test "a web send repeated with the same idem key makes one command" do
    Application.put_env(:polianka, :test_native_command_sender, fn _edge, _id, _frame ->
      {:ok, %{"accepted" => true}}
    end)

    on_exit(fn -> Application.delete_env(:polianka, :test_native_command_sender) end)

    {:ok, %{topic: t, manager: m}} =
      Topic.create("idem #{System.unique_integer([:positive])}",
        host: "edge-a",
        command: fn _, _, _ -> {:ok, "pending"} end
      )

    send = fn ->
      Topic.command(t, %{
        "op" => "rpc",
        "node" => m,
        "args" => %{"rpc" => %{"type" => "prompt", "message" => "hi"}},
        "actor" => "human",
        "via" => "web",
        "idem_key" => "web-same"
      })
    end

    {:ok, a} = send.()
    Process.sleep(200)
    {:ok, b} = send.()
    assert a["id"] == b["id"]
  end

  # 12-08: the hub's fold of a forwarded append lagged, so the server did not hold the first copy when the
  # web page sent it again (each send had timed out at 2 s): four commands, four deliveries of one message
  test "a resend the server did not fold yet keeps the same command id and one created event" do
    me = self()

    Application.put_env(:polianka, :test_native_command_sender, fn _edge, id, _frame ->
      send(me, {:sent, id})
      {:ok, %{"accepted" => true}}
    end)

    on_exit(fn -> Application.delete_env(:polianka, :test_native_command_sender) end)

    {:ok, %{topic: t, manager: m}} =
      Topic.create("idem lag #{System.unique_integer([:positive])}",
        host: "edge-a",
        command: fn _, _, _ -> {:ok, "pending"} end
      )

    send_once = fn ->
      Topic.command(t, %{
        "op" => "rpc",
        "node" => m,
        "args" => %{"rpc" => %{"type" => "prompt", "message" => "hi"}},
        "actor" => "human",
        "via" => "web",
        "idem_key" => "web-lagged"
      })
    end

    {:ok, a} = send_once.()
    # the fold that never happened: the server forgets the command it stored
    :sys.replace_state(Topic.whereis(t), fn st -> %{st | commands: Map.delete(st.commands, a["id"])} end)
    {:ok, b} = send_once.()
    assert a["id"] == b["id"]

    {:ok, evs} = Polianka.EventStore.Reader.read(:idem_dedupe_store, t, 0, 1000)
    created = Enum.filter(evs, &(&1["type"] == "command.created" and &1["payload"]["cmd_id"] == a["id"]))
    assert length(created) == 1
  end
end
