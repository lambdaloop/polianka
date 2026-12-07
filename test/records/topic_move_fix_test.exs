defmodule Polianka.Records.TopicMoveFixTest do
  @moduledoc """
  Lane H review fixes: fresh move ids, an atomic cancel, the deadline text, the c13 backfill / rollback / hello
  pieces of `topic_home` and the `topic_meta` reconciler.
  """
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Config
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

  defp switch(s, mode, topic \\ @topic) do
    {:ok, _} = Switch.set(s, "lili", "topic_home", topic, mode)
    {:ok, _} = Switch.set(s, "lili", "topic_move", topic, mode)
  end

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
      {:ok, %{id: one}} = MoveRec.request_move(s, "lili", @topic, "b")
      assert %{reason: "topic_move and topic_home" <> _} = await_request_state(s, "topic_move", one, "failed")

      switch(s, "new")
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
      switch(s, "new")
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
      switch(s, "new")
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
    test "one wanted per catalog row, never over a decision", %{store: s} do
      :ok = Catalog.put(s, "t2", Catalog.moved_row("b", 0, "two", "/w/two"))
      :ok = Catalog.put(s, "t3", %{"owner" => "live", "window_epoch" => 0})
      assert {:ok, 2} = HomeBackfill.run(s, core: "core")

      assert %{version: 1, data: %{"home" => "b", "slug" => "two", "cwd" => "/w/two"}, owner: "node:t2"} =
               wanted(s, "t2")

      assert %{version: 1, data: %{"home" => "core"}} = wanted(s, "t3")
      assert {:ok, 0} = HomeBackfill.run(s, core: "core")

      # new mode: the records decide, a stale catalog row does not overwrite them
      switch(s, "new", "t2")
      {:ok, _} = Store.want(s, "lili", "topic_home", "t2", merge: %{"home" => "c"})
      assert {:ok, 0} = HomeBackfill.run(s, core: "core")
      assert %{version: 2, data: %{"home" => "c"}} = wanted(s, "t2")
    end

    test "in old mode a catalog move is followed once", %{store: s} do
      :ok = Catalog.put(s, "t2", Catalog.moved_row("b", 0, "two", "/w/two"))
      {:ok, 1} = HomeBackfill.run(s, core: "core")
      :ok = Catalog.put(s, "t2", Catalog.moved_row("c", 0, "two", "/w/two"))
      assert {:ok, 1} = HomeBackfill.run(s, core: "core")
      assert %{version: 2, data: %{"home" => "c"}} = wanted(s, "t2")
      assert {:ok, 0} = HomeBackfill.run(s, core: "core")
    end

    test "the hub sweep runs the backfill", %{store: s} do
      :ok = Catalog.put(s, "t2", Catalog.moved_row("b", 0, "two", "/w/two"))
      assert [] = MoveRec.keys(%{store: s, core: "core"})
      assert %{data: %{"home" => "b"}} = wanted(s, "t2")
    end
  end

  describe "c13 rule 4: rollback rebuilds the catalog from the last wanted" do
    test "rows follow the wanted home, a core home is a live row", %{store: s} do
      :ok = Catalog.put(s, "t2", Catalog.moved_row("b", 3, "two", "/w/two"))
      :ok = Catalog.put(s, "t3", Catalog.moved_row("b", 0, "three", "/w/three"))
      :ok = Catalog.put(s, "t4", Catalog.moved_row("b", 0, "four", "/w/four"))
      {:ok, 3} = HomeBackfill.run(s, core: "core")
      switch(s, "new", "t2")
      {:ok, _} = Switch.set(s, "lili", "topic_home", "t3", "shadow")
      {:ok, _} = Store.want(s, "lili", "topic_home", "t2", merge: %{"home" => "c"})
      {:ok, _} = Store.want(s, "lili", "topic_home", "t3", merge: %{"home" => "core"})
      {:ok, _} = Store.want(s, "lili", "topic_home", "t4", merge: %{"home" => "c"})
      assert {:ok, 2} = HomeBackfill.rollback(s, core: "core")
      assert %{"owner" => "topic_node", "home" => "c", "window_epoch" => 3, "slug" => "two"} = Catalog.get(s, "t2")
      assert %{"owner" => "live"} = Catalog.get(s, "t3")
      # t4 was never switched: its catalog row is the truth and stays
      assert %{"owner" => "topic_node", "home" => "b"} = Catalog.get(s, "t4")
      assert {:ok, 0} = HomeBackfill.rollback(s, core: "core")
    end

    test "the hub sweep rebuilds the catalog only under the rollback flag", %{store: s} do
      :ok = Catalog.put(s, "t2", Catalog.moved_row("b", 0, "two", "/w/two"))
      {:ok, 1} = HomeBackfill.run(s, core: "core")
      switch(s, "new", "t2")
      {:ok, _} = Store.want(s, "lili", "topic_home", "t2", merge: %{"home" => "c"})
      MoveRec.keys(%{store: s, core: "core"})
      # new mode: the catalog reads the record (one home for both lanes); the entity row is not rebuilt yet
      assert %{"home" => "c"} = Catalog.get(s, "t2")
      assert %{"home" => "b"} = Catalog.entities(s)["t2"]

      Config.put_test(:records_rollback, true)
      MoveRec.keys(%{store: s, core: "core"})
      assert %{"home" => "c"} = Catalog.get(s, "t2")
      assert %{version: 2, data: %{"home" => "c"}} = wanted(s, "t2")

      # later sweeps under the flag follow the old path's catalog moves instead of undoing them
      :ok = Catalog.put(s, "t2", Catalog.moved_row("d", 0, "two", "/w/two"))
      MoveRec.keys(%{store: s, core: "core"})
      assert %{"home" => "d"} = Catalog.get(s, "t2")
      assert %{version: 3, data: %{"home" => "d"}} = wanted(s, "t2")
    end

    test "a finished move mirrors its home into the catalog", %{store: s} do
      assert {:ok, 1} = HomeBackfill.mirror(s, @topic, to: "b", core: "core")
      assert %{"owner" => "topic_node", "home" => "b"} = Catalog.get(s, @topic)
      assert {:ok, 0} = HomeBackfill.mirror(s, @topic, to: "b", core: "core")
      assert {:ok, 1} = HomeBackfill.mirror(s, @topic, to: "core", core: "core")
      assert %{"owner" => "live"} = Catalog.get(s, @topic)
    end
  end

  describe "c13 rule 4: rollback hands open moves back to the old path" do
    setup %{store: s} do
      switch(s, "new")
      home(s, "a")
      :ok
    end

    test "under the rollback flag a running move fails, the home goes back and the catalog follows", %{store: s} do
      {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
      assert %{state: "running"} = r = to_running(s, id)
      assert %{version: 2, data: %{"home" => "b"}} = wanted(s)

      Config.put_test(:records_rollback, true)
      assert "old" = Switch.mode(s, "topic_move", @topic)
      assert :hand_back = MoveRec.reconcile(r, nil, %{store: s})
      assert {:ok, _} = MoveRec.finish(r, :hand_back, ctx(s, id))
      assert %{state: "failed", reason: "handed back to the old path" <> why} = move(s, id)
      assert why =~ "nothing moved, the home went back to a"
      assert %{version: 3, data: %{"home" => "a", "from" => "b"}} = wanted(s)
      assert %{"owner" => "topic_node", "home" => "a"} = Catalog.get(s, @topic)
      # a stale second pass writes nothing
      assert {:ok, _} = MoveRec.finish(r, :hand_back, ctx(s, id))
      assert %{version: 3} = wanted(s)
      assert %{state: "failed"} = move(s, id)
    end

    test "a per-topic flip back to old through the switch hands a started move over where it is", %{store: s} do
      {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
      to_running(s, id)

      {:ok, r} =
        Store.advance(s, "hub", "topic_move", id, "running", %{reason: "test", data: %{"step" => "started"}})

      {:ok, _} = Switch.set(s, "lili", "topic_move", @topic, "old")
      assert :hand_back = MoveRec.reconcile(r, nil, %{store: s})
      assert {:ok, _} = MoveRec.finish(r, :hand_back, ctx(s, id))
      assert %{state: "failed", reason: reason} = move(s, id)
      assert reason =~ "b had already started, tfix stays on b"
      assert %{version: 2, data: %{"home" => "b"}} = wanted(s)
      assert %{"owner" => "topic_node", "home" => "b"} = Catalog.get(s, @topic)
    end

    test "the hub runner hands back an open move when the topic flips back to old", %{store: s} do
      {:ok, %{id: id}} = MoveRec.request_move(s, "lili", @topic, "b")
      to_running(s, id)

      start_runner(s,
        id: :hand_back_hub,
        reconciler: MoveRec,
        owner: "hub",
        kinds: ["topic_move"],
        state: %{store: s, core: "core"},
        sweep_ms: 30
      )

      {:ok, _} = Switch.set(s, "lili", "topic_home", @topic, "old")
      assert %{state: "failed"} = await_request_state(s, "topic_move", id, "failed")
      assert %{version: 3, data: %{"home" => "a"}} = wanted(s)
      assert %{"home" => "a"} = Catalog.get(s, @topic)
      # the old path owns the topic now: a new move is refused, not accepted
      {:ok, %{id: id2}} = MoveRec.request_move(s, "lili", @topic, "c")
      assert %{reason: reason} = await_request_state(s, "topic_move", id2, "failed")
      assert reason =~ "not switched on"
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
      switch(s, "new")
      home(s, "b")
      assert {:nack, "not_home", "this topic lives on b"} = HomeRec.hello_verdict(s, @topic, hello("c"), 0)
      assert :accept = HomeRec.hello_verdict(s, @topic, hello("b"), 0)
      assert %{"owner" => "topic_node", "home" => "b"} = Catalog.get(s, @topic)
    end

    test "new: the old home of an unfinished handoff still reaches the hub", %{store: s} do
      switch(s, "new")
      home(s, "a")
      {:ok, _} = Store.want(s, "hub", "topic_home", @topic, merge: %{"home" => "b", "from" => "a"})
      assert :accept = HomeRec.hello_verdict(s, @topic, hello("a"), 0)
      # the catalog moves with the move (new mode: it reads the record's home), not with the old home's hello
      assert %{"home" => "b"} = Catalog.get(s, @topic)
      assert %{"home" => "b", "from" => "a"} = wanted(s).data

      {:ok, _} =
        Store.see(s, @node, "topic_home", @topic,
          seen_version: 2,
          state: "running",
          reason: "test",
          data: %{"home" => "b"}
        )

      assert {:nack, "not_home", _} = HomeRec.hello_verdict(s, @topic, hello("a"), 0)
    end

    test "a node without the topic_home cap stays on the old verdict", %{store: s} do
      switch(s, "new")
      home(s, "b")
      caps = Switch.caps() -- [Switch.kind_cap("topic_home")]
      assert HomeRec.hello_verdict(s, @topic, hello("a", caps), 0) == Catalog.reconcile(s, @topic, hello("a", caps), 0)
      assert HomeRec.hello_verdict(s, @topic, hello("a", nil), 0) == Catalog.reconcile(s, @topic, hello("a", nil), 0)
    end

    test "old and shadow answer with today's catalog verdict", %{store: s} do
      home(s, "b")
      today = Catalog.reconcile(s, @topic, hello("a"), 0)
      assert HomeRec.hello_verdict(s, @topic, hello("a"), 0) == today
      switch(s, "shadow")
      assert HomeRec.hello_verdict(s, @topic, hello("a"), 0) == today
    end

    test "no wanted record yet: today's verdict", %{store: s} do
      switch(s, "new")
      today = Catalog.reconcile(s, @topic, hello("a"), 0)
      assert HomeRec.hello_verdict(s, @topic, hello("a"), 0) == today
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
