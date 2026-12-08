defmodule Polianka.Records.Kit.CopyCheckKitTest do
  # c13/c14: the hub's copy_check reconciler runs the shared kit. Each write adds a row to the node's copy of
  # topic t<slot> (the hub copy gets the odd rows, so the even ones are holes) and bumps the wanted record; the fake
  # hub answers from the node store and fills the hub store.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.EventStore
  alias Polianka.Records.Store
  alias Polianka.TopicLink.{CopyCheck, CopyChecker}

  defmodule FakeHub do
    use GenServer
    alias Polianka.TopicLink.Replica
    def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))
    def init(st), do: {:ok, Map.put(st, :links, %{})}

    def handle_call({:link, topic}, _from, st), do: {:reply, :ok, put_in(st.links[topic], %{up: true})}
    def handle_call(:links, _from, st), do: {:reply, st.links, st}

    def handle_call({:ask, topic, q, args, _timeout}, _from, st),
      do: {:reply, CopyCheck.answer(st.node, topic, q, args), st}

    def handle_call({:heal_from, _topic, _seq}, _from, st), do: {:reply, :ok, st}

    def handle_call({:fill, topic, evs, _timeout}, _from, st),
      do: {:reply, Replica.fill(st.hub, topic, evs), st}
  end

  setup do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    :ok
  end

  @tag timeout: 600_000
  property("copy checks pass the reconciler kit", do: check_reconciler(adapter()))

  defp adapter do
    %{
      reconciler: CopyChecker,
      kinds: ["copy_check"],
      owner: "hub",
      writer: "hub",
      setup: fn store ->
        for {{:kit_seq, _} = k, _} <- Process.get(), do: Process.delete(k)
        dir = Path.join(System.tmp_dir!(), "copy_kit_#{System.unique_integer([:positive])}")
        File.mkdir_p!(dir)
        # one atom per kit run, test-only
        # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
        name = :"copy_kit_node_#{System.unique_integer([:positive])}"
        opts = [path: Path.join(dir, "node.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off]
        start_supervised!({EventStore, opts}, id: name)
        hub = start_supervised!({FakeHub, node: name, hub: store}, id: {:fake_hub, name})
        Process.put(:kit_copy, %{node: name, hub: hub, dir: dir, id: name})
        %{store: store, hub: hub, every_ms: 600_000}
      end,
      teardown: fn _ ->
        c = Process.get(:kit_copy)
        stop_supervised({:fake_hub, c.id})
        stop_supervised(c.id)
        File.rm_rf(c.dir)
      end,
      write: fn ctx, slot, n ->
        t = "t#{slot}"
        c = Process.get(:kit_copy)
        seq = Process.get({:kit_seq, t}, 0) + 1
        Process.put({:kit_seq, t}, seq)
        {:ok, _} = EventStore.append_raw(c.node, [ev(t, seq)])
        # the link copies the odd rows only: the even ones are holes the checker must fill
        if rem(seq, 2) == 1, do: {:ok, _} = EventStore.append_raw(ctx.store, [ev(t, seq)])
        :ok = GenServer.call(c.hub, {:link, t})
        {:ok, _} = Store.want(ctx.store, "hub", "copy_check", t, topic: t, owner: "hub", data: %{"n" => n})
        {"copy_check", t}
      end,
      check: fn ctx ->
        for {"copy_check", t} <- ctx.keys, w = Store.get(ctx.store, "copy_check", t, "wanted"), w.state != "ending" do
          s = Store.get(ctx.store, "copy_check", t, "seen")
          rows = Process.get({:kit_seq, t}, 0)
          # a prefix up to the last copied (odd) row, holes filled
          copied = rows - rem(rows + 1, 2)
          assert %{state: "ok", data: %{"count" => ^copied, "home_seq" => ^rows}} = s
        end
      end
    }
  end

  defp ev(t, seq),
    do: %{
      "id" => "#{t}-e#{seq}",
      "topic" => t,
      "seq" => seq,
      "node" => "n1",
      "ts" => "2026-12-01T10:00:00Z",
      "type" => "post.created",
      "payload" => %{"i" => seq}
    }
end
