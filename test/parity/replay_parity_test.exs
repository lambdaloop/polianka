defmodule Polianka.ReplayParityTest do
  @moduledoc """
  One synthetic event stream, four ways to fold it, one answer:

    1. plain `Projection.new/apply/finalize` (the golden file `test/parity/golden/*.json`)
    2. `Topic.Server` replay from the store
    3. `Topic.Server` restored from a checkpoint written half way, then the rest replayed
    4. `Core.ToolHandler`'s global projection

  A refactor of the fold, the store read path, checkpointing or the handler that changes what a
  projection holds fails here with the first differing line of the dump. Intended changes:
  `mix parity.capture` (or UPDATE_GOLDEN=1) rewrites the golden. The `:replay` variant uses a
  few thousand events and runs with `mix parity.full`.
  """
  use ExUnit.Case, async: false

  alias Polianka.Core.ToolHandler
  alias Polianka.{EventStore, Parity, Projection, Topic}
  alias Polianka.Topic.Server
  alias PoliankaWeb.Fixtures

  @moduletag timeout: 300_000

  setup_all do
    Fixtures.start_core()
    # a store of its own: rowids and seqs are the stream's, not whatever other tests appended
    saved = Application.get_env(:polianka, Polianka.Topic)
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, saved) end)
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_parity")
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"parity_store_#{System.unique_integer([:positive])}"

    {:ok, _} =
      start_supervised(
        {EventStore,
         path: Path.join(dir, "core.db"),
         name: name,
         segment_ms: :off,
         disk_ms: :off,
         backup_hour: :off},
        id: name
      )

    cfg = Application.get_env(:polianka, Polianka.Topic) |> Keyword.put(:store_name, name)
    Application.put_env(:polianka, Polianka.Topic, cfg)
    on_exit(fn -> Enum.each([Parity.topic_a(), Parity.topic_b()], &stop_topic/1) end)
    {:ok, store: name}
  end

  defp append(store, pairs) do
    for {topic, e} <- pairs, do: {:ok, _} = EventStore.append(store, topic, [e], 10_000)
    :ok
  end

  defp stored(store, topic) do
    Stream.unfold(0, fn
      after_seq ->
        case EventStore.read(store, topic, after_seq, 250) do
          {:ok, []} -> nil
          {:ok, rows} -> {rows, List.last(rows)["seq"]}
        end
    end)
    |> Enum.concat()
  end

  defp stop_topic(topic) do
    with pid when is_pid(pid) <- Topic.whereis(topic) do
      # GenServer.stop runs terminate/2 (the checkpoint). Topic.Server does not trap exits, so a
      # supervisor shutdown alone writes none (recorded in evidence/00.md).
      try do
        GenServer.stop(pid, :normal, 10_000)
      catch
        :exit, _ -> :ok
      end

      for sup <- DynamicSupervisor.which_children(Polianka.Topics) |> Enum.map(&elem(&1, 1)),
          is_pid(sup) do
        children = try(do: Supervisor.which_children(sup), catch: (:exit, _ -> []))

        if pid in Enum.map(children, &elem(&1, 1)),
          do: DynamicSupervisor.terminate_child(Polianka.Topics, sup)
      end

      Polianka.TestWait.until(fn -> Topic.whereis(topic) == nil end, 5_000)
    end

    :ok
  end

  defp topic_dump(topic) do
    {:ok, _} = Topic.ensure_started(topic)
    {:ok, st} = Topic.projection_state(topic)
    Projection.dump(st)
  end

  defp assert_golden(name, dump) do
    case Parity.check_golden(name, dump) do
      :ok -> :ok
      {:diff, text} -> flunk(text)
    end
  end

  defp assert_same(a, b, label) do
    ja = Parity.canonical_json(a)
    jb = Parity.canonical_json(b)
    assert ja == jb, "#{label}: dumps differ\n" <> first_diff(ja, jb)
  end

  defp first_diff(a, b) do
    Enum.zip(String.split(a, "\n"), String.split(b, "\n"))
    |> Enum.with_index(1)
    |> Enum.find_value("(one is a prefix of the other)", fn {{x, y}, i} ->
      if x != y, do: "line #{i}:\n  a: #{x}\n  b: #{y}"
    end)
  end

  describe "small stream" do
    test "plain fold matches the golden (global and per topic)" do
      pairs = Parity.events(:small)
      assert_golden("global", pairs |> Parity.fold_pairs() |> Projection.dump())

      assert_golden(
        "topic_a",
        pairs |> Parity.only(Parity.topic_a()) |> Parity.fold_pairs() |> Projection.dump()
      )
    end

    test "Topic.Server replay equals the fold of what the store holds", %{store: store} do
      append(store, Parity.events(:small))
      expected = store |> stored(Parity.topic_a()) |> Parity.fold() |> Projection.dump()
      assert_same(topic_dump(Parity.topic_a()), expected, "topic replay")
      assert_golden("topic_a", topic_dump(Parity.topic_a()))
    end

    test "Topic.Server restored from a half checkpoint equals a full replay", %{store: store} do
      pairs = Parity.events(:small) |> Parity.only(Parity.topic_a())
      {first, rest} = Enum.split(pairs, div(length(pairs), 2))
      append(store, first)
      assert {:ok, _} = Topic.ensure_started(Parity.topic_a())
      {:ok, _} = Topic.projection_state(Parity.topic_a())
      # terminate writes the checkpoint covering the first half
      stop_topic(Parity.topic_a())
      ck = EventStore.checkpoint_get(store, Server.ckpt_key(Parity.topic_a()))
      assert match?({seq, _} when is_integer(seq), ck), "stopping the topic wrote no checkpoint"
      append(store, rest)
      assert_golden("topic_a", topic_dump(Parity.topic_a()))
    end

    test "Topic.Server upgrades a v1 (map projection) checkpoint and equals a full replay", %{store: store} do
      pairs = Parity.events(:small) |> Parity.only(Parity.topic_a())
      {first, rest} = Enum.split(pairs, div(length(pairs), 2))
      append(store, first)
      half = stored(store, Parity.topic_a())
      seq = List.last(half)["seq"]
      # what a vsn 3 server wrote under the bare topic key
      old = %{proj: Parity.fold(half), ingest: Polianka.Topic.Ingest.new(), commands: %{}, deleted: false}
      :ok = EventStore.checkpoint_put(store, Parity.topic_a(), seq, old)
      append(store, rest)
      assert_golden("topic_a", topic_dump(Parity.topic_a()))
      stop_topic(Parity.topic_a())
      # the next start reads the v2 checkpoint the upgraded server wrote, the v1 row stays for a downgrade
      assert {^seq, %{proj: _}} = EventStore.checkpoint_get(store, Parity.topic_a())
      assert {s2, %{v: 2}} = EventStore.checkpoint_get(store, Server.ckpt_key(Parity.topic_a()))
      assert s2 > seq
      assert_golden("topic_a", topic_dump(Parity.topic_a()))
    end

    test "Core.ToolHandler's global projection matches the golden", %{store: store} do
      append(store, Parity.events(:small))
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      name = :"parity_handler_#{System.unique_integer([:positive])}"

      {:ok, _} =
        start_supervised({ToolHandler, name: name, store: store, checkpoint: false}, id: name)

      # calls wait in the mailbox until the replay after init is done
      assert_golden("global", name |> ToolHandler.projection() |> Projection.dump())
    end
  end

  describe "big stream" do
    @describetag :replay

    test "all four ways agree on a few thousand events", %{store: store} do
      pairs = Parity.events({:big, 3_000})
      append(store, pairs)

      expected_a = store |> stored(Parity.topic_a()) |> Parity.fold() |> Projection.dump()
      assert_same(topic_dump(Parity.topic_a()), expected_a, "topic replay")

      stop_topic(Parity.topic_a())

      assert_same(
        topic_dump(Parity.topic_a()),
        expected_a,
        "topic restore from its own checkpoint"
      )

      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      name = :"parity_handler_big_#{System.unique_integer([:positive])}"

      {:ok, _} =
        start_supervised({ToolHandler, name: name, store: store, checkpoint: false}, id: name)

      assert_same(
        Projection.dump(ToolHandler.projection(name)),
        Parity.fold_pairs(pairs) |> Projection.dump(),
        "tool handler vs plain fold"
      )
    end
  end
end
