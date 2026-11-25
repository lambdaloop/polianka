defmodule Polianka.MockContractsTest do
  # Core and edge contracts exercised through Mox mocks of their behaviours (item 16).
  use ExUnit.Case, async: false
  import Mox
  alias Polianka.Core.ToolHandler
  alias Polianka.Edge.Runtime
  alias Polianka.EventStore

  @moduletag :tmp_dir
  setup :set_mox_global
  setup :verify_on_exit!

  defp behaviours(mod), do: mod.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

  test "the real stores declare the behaviours the mocks are built from" do
    assert Polianka.EventStore.Behaviour in behaviours(EventStore)
    assert Polianka.LedgerStore in behaviours(Polianka.Root.Ledger)
    assert Polianka.EdgeLink.Adapter in behaviours(Polianka.EdgeLink.Client)
  end

  test "core: the tool handler replays fully when the mocked store has no checkpoint, then retries a timeout", %{tmp_dir: dir} do
    {:ok, store} =
      EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)

    calls = :counters.new(1, [])

    # the first read times out, the second finds no checkpoint (mock), so the handler falls back to a full rebuild
    expect(Polianka.EventStoreMock, :checkpoint_get, 2, fn _store, _key ->
      :counters.add(calls, 1, 1)
      if :counters.get(calls, 1) == 1, do: {:error, :timeout}, else: nil
    end)

    get = &Polianka.EventStoreMock.checkpoint_get/2
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, page: 7, checkpoint_get: get, checkpoint_backoff_ms: 1)
    assert %{from: :full} = ToolHandler.last_replay(h)
    GenServer.stop(h)
  end

  defmodule DeadSession do
    @moduledoc false
    def send_message(_id, _text, _opts \\ []), do: :ok
    def steer(id, text, opts \\ []), do: send_message(id, text, opts)
    def note_human(_id, _text), do: :ok
    def info(_), do: %{status: :idle}
    def request(_, _), do: :ok
  end

  test "edge: the runtime publishes through the link adapter (mock) with the node and topic", %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    me = self()
    rt = :"rt_mock_#{System.unique_integer([:positive])}"

    stub(Polianka.EdgeLinkMock, :publish_nowait, fn link, id, topic, ev ->
      send(me, {:published, link, id, topic, ev})
      :ok
    end)

    {:ok, _} =
      Runtime.start_link(name: rt, root: Path.join(dir, "rt"), edge: "edgem", link: me, link_mod: Polianka.EdgeLinkMock,
        start: fn o -> send(me, {:start, o}); {:ok, self()} end, stop: fn _ -> :ok end, session: DeadSession)

    Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "worker", "name" => "w", "spawn" => nil})
    assert_receive {:start, _}, 5_000
    assert_receive {:published, ^me, "m1", "t1", %{"type" => type, "node" => "m1"}}, 5_000
    assert is_binary(type)
  end
end
