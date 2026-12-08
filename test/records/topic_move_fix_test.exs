defmodule Polianka.Records.TopicMoveFixTest do
  @moduledoc """
  Lane H review fixes: fresh move ids, an atomic cancel, the deadline text, the c13 backfill / hello
  pieces of `topic_home` and the `topic_meta` reconciler.
  """
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Store, Switch}
  alias Polianka.TopicLink.{Catalog, HomeBackfill, HomeRec, MetaRec, MoveRec}

  # the runner finds keys/1 with function_exported?, which is false while the module is not loaded yet
  setup_all do
    Enum.each([HomeRec, MoveRec, MetaRec], &Code.ensure_loaded!/1)
    :ok
  end

  # a topic of its own: Polianka.Records.Shadow counts per {kind, topic} in one global table and
  # topic_home_test.exs (async too) asserts a clean shadow report for "t1"
  @topic "tfix"
  @node "node:tfix"

  setup do
    {:ok, store: start_store(:event_store)}
  end

  defp entity(s, topic, row),
    do: Polianka.EventStore.entity_put(s, "topic_owner", topic, "hub:owners", row)

  defp home(s, host),
    do: {:ok, _} = Store.want(s, "lili", "topic_home", @topic, topic: @topic, owner: @node, data: %{"home" => host})

  defp wanted(s, topic \\ @topic), do: Store.get(s, "topic_home", topic, "wanted")
  defp move(s, id), do: Store.get(s, "topic_move", id, "request")
  defp ctx(s, id), do: %{store: s, writer: "hub", key: {"topic_move", id}}

  # one hub pass by hand: accept, then the atomic want + running write
  defp to_running(s, id) do
    {:ok, r} = Store.advance(s, "hub", "topic_move", id, "accepted", %{reason: "test"})
    {:ok, _} = MoveRec.finish(r, MoveRec.reconcile(r, nil, %{store: s}), ctx(s, id))
    move(s, id)
  end

  describe "move ids" do
    test "a retry after a refused move is a new request, not a silent no-op", %{store: s} do
      home(s, "a")
      hub = start_runner(s, id: :hub, reconciler: MoveRec, owner: "hub", kinds: ["topic_move"], state: %{store: s})
      _ = hub
      {:ok, %{id: one}} = MoveRec.request_move(s, "lili", @topic, "a")
      assert %{reason: "tfix already lives on" <> _} = await_request_state(s, "topic_move", one, "failed")

      assert {:ok, %{id: two, state: "new"}} = MoveRec.request_move(s, "lili", @topic, "b")
      assert two != one
      assert %{state: st} = await_request_state(s, "topic_move", two, "running")
      assert st == "running"
    end

    test "an explicit id retries idempotently while open and is refused once final or for another target",
         %{store: s} do
      home(s, "a")
      {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b", id: "m1")
      assert id == "m1"
      assert {:ok, %{id: "m1", state: "new"}} = MoveRec.request_move(s, "lili", @topic, "b", id: "m1")
      assert {:error, {:id_taken, "new"}} = MoveRec.request_move(s, "lili", @topic, "c", id: "m1")
      {:ok, _} = Store.advance(s, "hub", "topic_move", "m1", "failed", %{reason: "test"})
      assert {:error, {:id_taken, "failed"}} = MoveRec.request_move(s, "lili", @topic, "b", id: "m1")
    end
  end

  describe "cancel" do
    setup %{store: s} do
      home(s, "a")
      :ok
    end

    test "cancel puts the home back in the same write as the cancelled state", %{store: s} do
      {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
      assert %{state: "running", data: %{"v" => 2}} = to_running(s, id)
      assert %{version: 2, data: %{"home" => "b"}} = wanted(s)
      assert {:ok, %{state: "cancelled"}} = MoveRec.cancel_move(s, "lili", id)
      assert %{version: 3, data: %{"home" => "a", "from" => "b"}} = wanted(s)
      assert %{state: "cancelled"} = move(s, id)
      # cancelling twice changes nothing
      assert {:error, {:final, "cancelled"}} = MoveRec.cancel_move(s, "lili", id)
      assert %{version: 3} = wanted(s)
    end

    test "a cancel before the hub wrote the home: the hub's stale pass writes nothing", %{store: s} do
      {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
      {:ok, r} = Store.advance(s, "hub", "topic_move", id, "accepted", %{reason: "test"})
      result = MoveRec.reconcile(r, nil, %{store: s})
      # Lili cancels between the hub's read and its write
      assert {:ok, %{state: "cancelled"}} = MoveRec.cancel_move(s, "lili", id)
      assert {:ok, :unchanged} = MoveRec.finish(r, result, ctx(s, id))
      assert %{version: 1, data: %{"home" => "a"}} = wanted(s)
      assert %{state: "cancelled"} = move(s, id)
    end

    test "a move whose new home started cannot be cancelled", %{store: s} do
      {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
      to_running(s, id)
      {:ok, _} = Store.advance(s, "hub", "topic_move", id, "running", %{reason: "test", data: %{"step" => "started"}})
      assert {:error, :already_started} = MoveRec.cancel_move(s, "lili", id)
      assert %{version: 2, data: %{"home" => "b"}} = wanted(s)
    end

    test "the hub sweep finishes the home rollback of a cancelled move", %{store: s} do
      {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
      to_running(s, id)
      # a cancel that only got its state written (as an older pjcode would): the sweep writes the home back
      {:ok, _} = Store.advance(s, "lili", "topic_move", id, "cancelled", %{reason: "old cancel"})
      assert %{version: 2, data: %{"home" => "b"}} = wanted(s)
      MoveRec.keys(%{store: s, core: "core"})
      assert %{version: 3, data: %{"home" => "a", "from" => "b"}} = wanted(s)
      MoveRec.keys(%{store: s, core: "core"})
      assert %{version: 3} = wanted(s)
    end
  end

  describe "deadline" do
    setup %{store: s} do
      home(s, "a")
      :ok
    end

    test "a move past its deadline before the home moved says nothing moved", %{store: s} do
      {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b", deadline_ms: 1)
      assert {:error, text} = MoveRec.reconcile(move(s, id), nil, %{store: s})
      assert text =~ "deadline passed at step new"
      assert text =~ "nothing moved, tfix stays on a"
    end

    test "a move past its deadline after the home moved says the move is still in progress", %{store: s} do
      {:ok, %{id: id}} =
        MoveRec.request_move(s, "lili", @topic, "b", deadline_ms: System.system_time(:millisecond) + 100)

      to_running(s, id)
      Process.sleep(120)
      assert {:error, text} = MoveRec.reconcile(move(s, id), nil, %{store: s})
      assert text =~ "deadline passed at step released"
      assert text =~ "the move is still in progress"
      assert text =~ "topic_home still wants tfix on b (version 2)"
      assert %{version: 2, data: %{"home" => "b"}} = wanted(s)
    end
  end

  describe "c13 rule 2: backfill from the owner catalog" do
    test "one wanted per catalog entity row, never over a decision", %{store: s} do
      entity(s, "t2", Catalog.moved_row("b", 0, "two", "/w/two"))
      entity(s, "t3", %{"owner" => "live", "window_epoch" => 0})
      assert {:ok, 2} = HomeBackfill.run(s, core: "core")

      assert %{version: 1, data: %{"home" => "b", "slug" => "two", "cwd" => "/w/two"}, owner: "node:t2"} =
               wanted(s, "t2")

      assert %{version: 1, data: %{"home" => "core"}} = wanted(s, "t3")
      assert {:ok, 0} = HomeBackfill.run(s, core: "core")

      # the records decide, a stale catalog entity row does not overwrite them
      {:ok, _} = Store.want(s, "lili", "topic_home", "t2", merge: %{"home" => "c"})
      assert {:ok, 0} = HomeBackfill.run(s, core: "core")
      assert %{version: 2, data: %{"home" => "c"}} = wanted(s, "t2")
    end

    test "a catalog write moves the wanted itself, the backfill has nothing left", %{store: s} do
      :ok = Catalog.put(s, "t2", Catalog.moved_row("b", 0, "two", "/w/two"))
      :ok = Catalog.put(s, "t2", Catalog.moved_row("c", 0, "two", "/w/two"))
      assert %{version: 2, data: %{"home" => "c"}} = wanted(s, "t2")
      assert {:ok, 0} = HomeBackfill.run(s, core: "core")
    end

    test "the hub sweep runs the backfill", %{store: s} do
      entity(s, "t2", Catalog.moved_row("b", 0, "two", "/w/two"))
      assert [] = MoveRec.keys(%{store: s, core: "core"})
      assert %{data: %{"home" => "b"}} = wanted(s, "t2")
    end

    test "a finished move mirrors its home into the catalog", %{store: s} do
      assert {:ok, 1} = HomeBackfill.mirror(s, @topic, to: "b", core: "core")
      assert %{"owner" => "topic_node", "home" => "b"} = Catalog.get(s, @topic)
      assert {:ok, 0} = HomeBackfill.mirror(s, @topic, to: "b", core: "core")
      assert {:ok, 1} = HomeBackfill.mirror(s, @topic, to: "core", core: "core")
      assert %{"owner" => "live"} = Catalog.get(s, @topic)
    end
  end

  describe "close and open without a records store" do
    test "no event store running is a quiet no-op" do
      assert :ok = HomeRec.close(:no_such_records_store, "hub", @topic)
      assert :ok = HomeRec.open(:no_such_records_store, "hub", @topic)
    end
  end

  describe "c13 rule 5: the hub's hello verdict" do
    defp hello(home, caps \\ Switch.caps()), do: %{"home" => home, "caps" => caps}

    setup %{store: s} do
      :ok = Catalog.put(s, @topic, Catalog.moved_row("a", 0, "one", "/w/one"))
      :ok
    end

    test "new: only the wanted home is accepted and it is mirrored into the catalog", %{store: s} do
      home(s, "b")
      assert {:nack, "not_home", "this topic lives on b"} = HomeRec.hello_verdict(s, @topic, hello("c"), 0)
      assert :accept = HomeRec.hello_verdict(s, @topic, hello("b"), 0)
      assert %{"owner" => "topic_node", "home" => "b"} = Catalog.get(s, @topic)
    end

    test "new: the old home of an unfinished handoff still reaches the hub", %{store: s} do
      home(s, "a")
      {:ok, _} = Store.want(s, "hub", "topic_home", @topic, merge: %{"home" => "b", "from" => "a"})
      assert :accept = HomeRec.hello_verdict(s, @topic, hello("a"), 0)
      # the catalog moves with the move (it reads the record's home), not with the old home's hello
      assert %{"home" => "b"} = Catalog.get(s, @topic)
      assert %{"home" => "b", "from" => "a"} = wanted(s).data

      {:ok, _} =
        Store.see(s, @node, "topic_home", @topic,
          seen_version: 3,
          state: "running",
          reason: "test",
          data: %{"home" => "b"}
        )

      assert {:nack, "not_home", _} = HomeRec.hello_verdict(s, @topic, hello("a"), 0)
    end

    test "a node without the topic_home cap gets the records verdict too", %{store: s} do
      home(s, "b")
      caps = Switch.caps() -- [Switch.kind_cap("topic_home")]
      assert {:nack, "not_home", _} = HomeRec.hello_verdict(s, @topic, hello("a", caps), 0)
      assert {:nack, "not_home", _} = HomeRec.hello_verdict(s, @topic, hello("a", nil), 0)
    end

    test "no wanted record yet: the catalog verdict", %{store: s} do
      today = Catalog.reconcile(s, "t9", hello("a"), 0)
      assert HomeRec.hello_verdict(s, "t9", hello("a"), 0) == today
    end
  end

  describe "topic_meta" do
    defmodule Names do
      @moduledoc "A fake projection: topic names, a taken name, renames."
      def new(names), do: elem(Agent.start(fn -> %{names: names, renames: 0} end), 1)

      def name(a, topic) do
        case Agent.get(a, & &1.names)[topic] do
          nil -> {:error, :not_found}
          n -> {:ok, n}
        end
      end

      def rename(a, topic, name) do
        Agent.get_and_update(a, fn st ->
          cond do
            not Map.has_key?(st.names, topic) -> {{:error, :not_found}, st}
            name == "" -> {{:error, :empty_name}, st}
            Enum.any?(st.names, fn {t, n} -> n == name and t != topic end) -> {{:error, {:name_taken, "other"}}, st}
            true -> {{:ok, %{"name" => name}}, %{st | names: Map.put(st.names, topic, name), renames: st.renames + 1}}
          end
        end)
      end

      def topics(a), do: {:ok, Enum.to_list(Agent.get(a, & &1.names))}
      def renames(a), do: Agent.get(a, & &1.renames)
    end

    defp meta_runner(s, names) do
      start_runner(s,
        id: :meta,
        reconciler: MetaRec,
        owner: "hub",
        kinds: ["topic_meta"],
        state: %{store: s, world: {Names, names}},
        sweep_ms: 30,
        sweep_on_start: true
      )
    end

    defp meta_mode(s, mode), do: {:ok, _} = Switch.set(s, "lili", "topic_meta", @topic, mode)

    test "new: a rename is applied with today's path and seen ok; a taken name is seen error", %{store: s} do
      names = Names.new(%{@topic => "one", "t2" => "two"})
      meta_mode(s, "new")
      meta_runner(s, names)
      # backfill: one wanted per projection topic, with its name
      assert %{state: "ok"} = await_seen(s, "topic_meta", @topic, 1)
      assert %{data: %{"name" => "two"}} = Store.get(s, "topic_meta", "t2", "wanted")
      assert Names.renames(names) == 0

      {:ok, %{version: 2}} = MetaRec.rename(s, "lili", @topic, "uno")
      assert %{state: "ok"} = await_seen(s, "topic_meta", @topic, 2)
      assert {:ok, "uno"} = Names.name(names, @topic)

      {:ok, %{version: 3}} = MetaRec.rename(s, "manager:m1", @topic, "two")
      assert %{state: "error", reason: "name_taken" <> _} = await_seen(s, "topic_meta", @topic, 3)
      assert {:ok, "uno"} = Names.name(names, @topic)
      assert Names.renames(names) == 1
    end

    test "old and shadow never rename", %{store: s} do
      names = Names.new(%{@topic => "one"})
      meta_mode(s, "shadow")
      {:ok, _} = MetaRec.rename(s, "lili", @topic, "uno")
      pair = Store.pair(s, "topic_meta", @topic)
      assert :skip = MetaRec.reconcile(pair, {:ok, "one"}, %{store: s, world: {Names, names}})
      meta_mode(s, "old")
      assert :skip = MetaRec.reconcile(pair, {:ok, "one"}, %{store: s, world: {Names, names}})
      assert {:ok, "one"} = Names.name(names, @topic)
    end

    test "shadow: a failed read of the name is skipped, not counted as a differ", %{store: s} do
      names = Names.new(%{@topic => "one"})
      meta_mode(s, "shadow")
      {:ok, _} = MetaRec.rename(s, "lili", @topic, "one")
      pair = Store.pair(s, "topic_meta", @topic)
      ctx = %{store: s, world: {Names, names}}
      Polianka.Records.Shadow.reset("topic_meta", @topic)
      assert :skip = MetaRec.reconcile(pair, {:error, "cannot read the name of #{@topic}: :timeout"}, ctx)
      assert %{differ: 0, same: 0} = Polianka.Records.Shadow.report("topic_meta", @topic)
      assert :skip = MetaRec.reconcile(pair, {:ok, "one"}, ctx)
      assert %{differ: 0, same: 1} = Polianka.Records.Shadow.report("topic_meta", @topic)
    end
  end
end
