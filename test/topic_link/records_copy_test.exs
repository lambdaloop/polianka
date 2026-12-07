defmodule Polianka.TopicLink.RecordsCopyTest do
  # lane G (answers.md G6a): the hub copies a node's topic-home records by cursor and checks the digest
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.Records.{Kinds, Store}
  alias Polianka.TopicLink.{CopyCheck, RecordsCopy}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    Kinds.put_test_kinds(%{
      "g_home" => %{home: :topic, shape: :wanted, deciders: ~w(lili), owners: ~w(node), lane: "G"}
    })

    on_exit(fn -> Kinds.put_test_kinds(%{}) end)
    {:ok, hub: store(dir, "hub"), node: store(dir, "node")}
  end

  defp store(dir, tag) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"rcopy_#{tag}_#{System.unique_integer([:positive])}"
    opts = [path: Path.join(dir, tag <> ".db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    start_supervised!({EventStore, opts}, id: name)
    name
  end

  defp want(node, id, data \\ %{}),
    do: {:ok, _} = Store.want(node, "lili", "g_home", id, %{owner: "node:t", topic: "t", data: data})

  defp env(hub, node, me \\ nil) do
    %{
      store: hub,
      topic: "t",
      ask: fn q, args ->
        if me, do: send(me, {:asked, q, args})
        # through JSON, as the wire carries it
        q |> then(&CopyCheck.answer(node, "t", &1, args)) |> json()
      end
    }
  end

  defp json({:ok, m}), do: {:ok, m |> JSON.encode!() |> JSON.decode!()}
  defp json(e), do: e

  defp ids(hub), do: hub |> RecordsCopy.copied("t") |> Enum.map(& &1.id) |> Enum.sort()

  test "the copy follows the node by cursor and the digests agree", %{hub: hub, node: node} do
    assert {:ok, %{"state" => "same", "count" => 0}} = RecordsCopy.sync(env(hub, node))

    for i <- 1..3, do: want(node, "r#{i}")
    assert {:ok, %{"state" => "same", "count" => 3}} = RecordsCopy.sync(env(hub, node))
    assert ids(hub) == ~w(r1 r2 r3)

    want(node, "r2", %{"x" => 1})
    want(node, "r4")
    assert {:ok, %{"state" => "same", "count" => 4, "hash" => hash}} = RecordsCopy.sync(env(hub, node, self()))
    # only the rows after the cursor came over
    assert_received {:asked, "records_home", %{"cursor" => c}} when c > 0
    assert Enum.find(RecordsCopy.copied(hub, "t"), &(&1.id == "r2")).data == %{"x" => 1}
    assert {:ok, %{"hash" => ^hash}} = CopyCheck.answer(node, "t", "records_digest", %{})
  end

  test "a row gone from the home is dropped from the copy", %{hub: hub, node: node} do
    for i <- 1..3, do: want(node, "r#{i}")
    assert {:ok, %{"state" => "same"}} = RecordsCopy.sync(env(hub, node))

    {:ok, _} = EventStore.call(node, {:q, "DELETE FROM records WHERE id = ?1", ["r2"]}, 5_000)
    assert {:ok, %{"state" => "resynced", "count" => 2}} = RecordsCopy.sync(env(hub, node))
    assert ids(hub) == ~w(r1 r3)
    assert {:ok, %{"state" => "same"}} = RecordsCopy.sync(env(hub, node))
  end

  test "a lost copy row is pulled again", %{hub: hub, node: node} do
    for i <- 1..3, do: want(node, "r#{i}")
    assert {:ok, _} = RecordsCopy.sync(env(hub, node))
    :ok = EventStore.entity_put_many(hub, [{"rec_copy", "t|g_home|r1|wanted", nil, nil}])
    assert ids(hub) == ~w(r2 r3)

    assert {:ok, %{"state" => "resynced", "count" => 3}} = RecordsCopy.sync(env(hub, node))
    assert ids(hub) == ~w(r1 r2 r3)
  end

  test "node errors and bad answers come back as errors", %{hub: hub} do
    assert {:error, :timeout} = RecordsCopy.sync(%{store: hub, topic: "t", ask: fn _, _ -> {:error, :timeout} end})

    assert {:error, "bad records_home answer" <> _} =
             RecordsCopy.sync(%{store: hub, topic: "t", ask: fn _, _ -> {:ok, %{}} end})

    assert {:error, "bad records_home answer" <> _} =
             RecordsCopy.sync(%{store: hub, topic: "t", ask: fn _, _ -> {:ok, 1} end})
  end
end
