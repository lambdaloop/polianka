defmodule Polianka.Records.MigrateTest do
  # lane M (c13): the migration switch from the hub, its checks, the topic flip over the records link, rollback
  use ExUnit.Case, async: false
  alias Polianka.Records.{Kinds, Link, Migrate, ReconcilerKit, Shadow, Store, Switch}
  alias Polianka.TopicLink.RecordsLink

  defmodule FakeLink do
    # the topic node's link to the hub: answers asks as the hub would, through JSON like the wire
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, Map.new(opts)}

    def handle_call({:ask, q, args, _t}, _from, st) do
      args = args |> JSON.encode!() |> JSON.decode!()

      reply =
        case RecordsLink.serve(st.hub, st.topic, q, args) do
          {:ok, m} -> {:ok, m |> JSON.encode!() |> JSON.decode!()}
          e -> e
        end

      {:reply, reply, st}
    end
  end

  defmodule Backfill do
    # a backfill that fails or succeeds as the test says
    def fail(_store), do: {:error, :boom}
    def ok(store), do: {:ok, Switch.stored_mode(store, "presence", "t1")}
  end

  @clean %{rows: []}
  @long_clean %{same: 40, differ: 0, explained: 1, first_ms: 0, last_diff_ms: nil, last_diffs: []}

  setup do
    hub = ReconcilerKit.start_store(:event_store)
    on_exit(fn -> Polianka.Config.delete_test(:records_rollback) end)
    {:ok, hub: hub}
  end

  # `extra` first: the first occurrence of a key wins
  defp opts(c, extra),
    do:
      extra ++
        [store: c.hub, monitors: @clean, wait_ms: 2_000, poll_ms: 10, backfill: false, now_ms: 10 * 3_600_000] ++
        [backup: false]

  test "refuses unknown kinds and bad modes", c do
    assert {:error, {:unknown_kind, "nope"}} = Migrate.flip("nope", "t1", "shadow", opts(c, []))
    assert {:error, {:bad_mode, "fast"}} = Migrate.flip("presence", "t1", "fast", opts(c, []))
  end

  test "a nonzero monitor of the kind refuses shadow and new, never old", c do
    nonzero = %{rows: [%{prop: "OnceEach", lane: "D2", status: :nonzero, kinds: ["wake"], samples: [], hits: []}]}

    assert {:error, {:monitors, ["OnceEach"]}} = Migrate.flip("wake", "t1", "shadow", opts(c, monitors: nonzero))
    assert Switch.stored_mode(c.hub, "wake", "t1") == "old"
    # a rollback passes whatever the monitors say (it is a hub-side write; the node is not linked here)
    assert {:error, {:not_caught_up, %{mode: "old"}}} =
             Migrate.flip("wake", "t1", "old", opts(c, monitors: nonzero, wait_ms: 0))
  end

  test "a monitor server that cannot be read refuses a flip forward and shows in status", c do
    down = fn -> exit(:noproc) end
    assert {:error, {:monitors, :down}} = Migrate.flip("presence", "t1", "shadow", opts(c, monitors: down))
    assert Switch.stored_mode(c.hub, "presence", "t1") == "old"
    assert {:ok, %{mode: "old"}} = Migrate.flip("presence", "t1", "old", opts(c, monitors: down))
    assert [%{monitors: :down} | _] = Migrate.status(store: c.hub, machine_store: nil, topics: ["t1"], monitors: down)
  end

  test "new is refused unless the stored mode is shadow", c do
    clean = opts(c, shadow: fn _, _ -> @long_clean end)
    assert {:error, {:not_in_shadow, "old"}} = Migrate.flip("presence", "t1", "new", clean)
    assert Switch.stored_mode(c.hub, "presence", "t1") == "old"

    # old -> shadow -> old -> new: the earlier shadow run does not count
    assert {:ok, _} = Migrate.flip("presence", "t1", "shadow", clean)
    assert {:ok, _} = Migrate.flip("presence", "t1", "old", clean)
    assert {:error, {:not_in_shadow, "old"}} = Migrate.flip("presence", "t1", "new", clean)

    assert {:ok, _} = Migrate.flip("presence", "t1", "shadow", clean)
    assert {:ok, %{mode: "new"}} = Migrate.flip("presence", "t1", "new", clean)
    # new -> new is a no-op, not a refusal
    assert {:ok, %{mode: "new"}} = Migrate.flip("presence", "t1", "new", clean)
  end

  test "a flip to shadow starts the shadow counters afresh", c do
    Shadow.reset("presence", "t1")
    Shadow.run("presence", "t1", 1, fn -> 2 end)
    assert %{differ: 1} = Shadow.report("presence", "t1")

    assert {:ok, _} = Migrate.flip("presence", "t1", "shadow", opts(c, []))
    assert %{same: 0, differ: 0, first_ms: nil} = Shadow.report("presence", "t1")
    # with no comparison since the flip, new stays refused (the stale diff-free window is gone)
    assert {:error, {:shadow_not_clean, _}} = Migrate.flip("presence", "t1", "new", opts(c, min_shadow_ms: 0))
  end

  test "new needs a clean shadow at least min_shadow_ms long", c do
    {:ok, _} = Switch.set(c.hub, "hub", "presence", "t1", "shadow")
    dirty = %{@long_clean | differ: 1, last_diff_ms: 9 * 3_600_000}
    short = %{@long_clean | first_ms: 9 * 3_600_000}
    never = %{@long_clean | same: 0, explained: 0, first_ms: nil}

    for r <- [dirty, short, never] do
      assert {:error, {:shadow_not_clean, %{report: ^r}}} =
               Migrate.flip("presence", "t1", "new", opts(c, shadow: fn _, _ -> r end))
    end

    assert Switch.stored_mode(c.hub, "presence", "t1") == "shadow"
    assert {:ok, %{mode: "new"}} = Migrate.flip("presence", "t1", "new", opts(c, shadow: fn _, _ -> @long_clean end))
    assert Switch.stored_mode(c.hub, "presence", "t1") == "new"
    assert Switch.applied?(c.hub, "presence", "t1")
  end

  test "a machine kind is written to the machine agent's store", c do
    machine = ReconcilerKit.start_store(:event_store)
    assert {:error, :no_machine_store} = Migrate.flip("sandbox", "w1", "shadow", opts(c, machine_store: nil))
    assert {:ok, %{mode: "shadow"}} = Migrate.flip("sandbox", "w1", "shadow", opts(c, machine_store: machine))
    assert Switch.stored_mode(machine, "sandbox", "w1") == "shadow"
    assert Switch.stored_mode(c.hub, "sandbox", "w1") == "old"
  end

  test "a topic flip reaches the node store over the records link and its seen comes back", c do
    node = ReconcilerKit.start_store(:event_store)
    link = start_supervised!({FakeLink, hub: c.hub, topic: "t1"})
    rl = start_supervised!({Link, store: node, topic: "t1", link: link, every_ms: 3_600_000, name: nil})

    flip = Task.async(fn -> Migrate.flip("watch", "t1", "shadow", opts(c, [])) end)
    wait_until(fn -> Switch.stored_mode(c.hub, "watch", "t1") == "shadow" end)
    refute Switch.applied?(c.hub, "watch", "t1")

    # the node is all-old: the link still pulls switches, applies them and pushes the seen half
    Link.sync(rl)
    assert Switch.mode(node, "watch", "t1") == "shadow"
    assert Switch.applied?(node, "watch", "t1")
    assert {:ok, %{kind: "watch", topic: "t1", mode: "shadow", version: 1}} = Task.await(flip)
    assert Switch.applied?(c.hub, "watch", "t1")

    # nothing new: a second pass writes nothing
    assert {:ok, 0} = Migrate.sync_switches(node, "t1", link)
  end

  test "the node resets its own shadow counters when it applies a shadow switch", c do
    node = ReconcilerKit.start_store(:event_store)
    link = start_supervised!({FakeLink, hub: c.hub, topic: "t1"})
    {:ok, _} = Switch.set(c.hub, "hub", "watch", "t1", "shadow")
    Shadow.run("watch", "t1", 1, fn -> 2 end)

    assert {:ok, 1} = Migrate.sync_switches(node, "t1", link)
    assert %{same: 0, differ: 0, first_ms: nil} = Shadow.report("watch", "t1")
  end

  test "the node never applies or pushes the switch of a hub kind", c do
    node = ReconcilerKit.start_store(:event_store)
    link = start_supervised!({FakeLink, hub: c.hub, topic: "t1"})

    # presence (home :hub) is applied by the flip on the hub, at once
    assert {:ok, %{mode: "shadow"}} = Migrate.flip("presence", "t1", "shadow", opts(c, []))
    hub_seen = Store.get(c.hub, "switch", Switch.id("presence", "t1"), "seen")
    assert %{seen_version: 1} = hub_seen

    assert {:ok, 0} = Migrate.sync_switches(node, "t1", link)
    # the wanted half came over (the node may read it) but the node wrote no seen half and pushed nothing
    assert Switch.stored_mode(node, "presence", "t1") == "shadow"
    assert Store.get(node, "switch", Switch.id("presence", "t1"), "seen") == nil
    assert Store.get(c.hub, "switch", Switch.id("presence", "t1"), "seen") == hub_seen
  end

  test "a topic flip not seen in time reports the row", c do
    assert {:error, {:not_caught_up, %{kind: "watch", wanted_version: 1, seen_version: nil, caught_up: false}}} =
             Migrate.flip("watch", "t1", "shadow", opts(c, wait_ms: 0))
  end

  test "rollback forces old everywhere and off restores the stored modes", c do
    {:ok, _} = Switch.set(c.hub, "hub", "watch", "t1", "new")
    {:ok, _} = Switch.set(c.hub, "hub", "presence", "t2", "shadow")

    Migrate.rollback_all(layer: :test)
    assert Switch.mode(c.hub, "watch", "t1") == "old"
    assert Switch.mode(c.hub, "presence", "t2") == "old"
    assert Switch.stored_mode(c.hub, "watch", "t1") == "new"

    Migrate.rollback_off(layer: :test)
    assert Switch.mode(c.hub, "watch", "t1") == "new"
    assert Switch.mode(c.hub, "presence", "t2") == "shadow"
  end

  test "status lists every kind on every topic, switches and machine switches", c do
    machine = ReconcilerKit.start_store(:event_store)
    {:ok, _} = Switch.set(c.hub, "hub", "watch", "t2", "shadow")
    {:ok, _} = Switch.set(machine, "hub", "sandbox", "w1", "new")

    # switched rows are compared where they run (shadow_report, here a stub); old rows read local counters only
    shadow = fn
      "watch", "t2" -> @long_clean
      "sandbox", "w1" -> %{@long_clean | same: 0, explained: 0}
      k, t -> flunk("asked the shadow of old #{k} on #{t}")
    end

    rows = Migrate.status(store: c.hub, machine_store: machine, topics: ["t1"], monitors: @clean, shadow: shadow)
    hub_kinds = for k <- Kinds.names(), k != "switch", not Migrate.machine_kind?(k), do: k

    for t <- ["t1", "t2"],
        k <- hub_kinds,
        do: assert(Enum.any?(rows, &(&1.kind == k and &1.topic == t)), "missing #{k} on #{t}")

    assert %{mode: "shadow", wanted_version: 1, caught_up: false, shadow: "40/0/1", monitors: []} =
             Enum.find(rows, &(&1.kind == "watch" and &1.topic == "t2"))

    assert %{mode: "new"} = Enum.find(rows, &(&1.kind == "sandbox" and &1.topic == "w1" and &1.shadow == "0/0/0"))

    assert %{mode: "old", wanted_version: nil, caught_up: true} =
             Enum.find(rows, &(&1.kind == "watch" and &1.topic == "t1"))

    out =
      ExUnit.CaptureIO.capture_io(fn ->
        Migrate.print_status(store: c.hub, machine_store: machine, topics: ["t1"], monitors: @clean, shadow: shadow)
      end)

    assert out =~ "records rollback: off"
    assert out =~ ~r/watch\s+t2\s+shadow/
  end

  test "every kind says where its backfill runs, or why it has none" do
    table = Migrate.backfills()
    assert Enum.sort(Map.keys(table)) == Kinds.names()

    for {kind, how} <- table do
      assert match?({:migrate, {m, f}} when is_atom(m) and is_atom(f), how) or
               match?({:lane, "" <> _}, how) or match?({:none, "" <> _}, how),
             "#{kind}: #{inspect(how)}"

      with {:migrate, {m, f}} <- how, do: assert(function_exported?(Code.ensure_loaded!(m), f, 1), kind)
    end

    assert {:migrate, {Polianka.TopicLink.Catalog, :backfill}} = table["topic_home"]
    assert {:lane, _} = table["watch"]
  end

  test "a failed backfill sets the switch back and the flip returns the error", c do
    fail = opts(c, backfill: true, backfills: %{"presence" => {Backfill, :fail}})
    assert {:error, {:backfill, {:error, :boom}}} = Migrate.flip("presence", "t1", "shadow", fail)
    assert Switch.stored_mode(c.hub, "presence", "t1") == "old"

    # the backfill runs after the switch is set (it reads the mode), and again on the next try
    ok = opts(c, backfill: true, backfills: %{"presence" => {Backfill, :ok}})
    assert {:ok, %{mode: "shadow"}} = Migrate.flip("presence", "t1", "shadow", ok)
    assert Switch.stored_mode(c.hub, "presence", "t1") == "shadow"
  end

  defp wait_until(f, n \\ 200) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("condition not reached")
      true -> Process.sleep(10) && wait_until(f, n - 1)
    end
  end
end
