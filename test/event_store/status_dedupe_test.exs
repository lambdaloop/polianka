defmodule Polianka.EventStore.StatusDedupeTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Flags, Parity, Projection}
  alias Polianka.EventStore.Reader
  alias Polianka.Topic.Append

  @moduletag :tmp_dir
  @ta "t_dd_a"
  @tb "t_dd_b"

  defp start(dir, name) do
    {:ok, pid} =
      EventStore.start_link(
        path: Path.join(dir, name),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    pid
  end

  defp remap(pairs) do
    Enum.map(pairs, fn {t, e} -> {if(t == Parity.topic_a(), do: @ta, else: @tb), e} end)
  end

  # every session.status twice in a row: the second one is a duplicate
  defp doubled(pairs) do
    pairs
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{t, %{"type" => "session.status"} = e}, i} -> [{t, e}, {t, Map.put(e, "id", "e_dup_#{i}")}]
      {pe, _} -> [pe]
    end)
    |> Enum.map(fn {t, e} -> {t, Map.put_new(e, "payload", %{})} end)
  end

  defp load(store, pairs) do
    for {{t, e}, i} <- Enum.with_index(pairs), do: {:ok, _} = EventStore.append(store, t, [Map.put(e, "id", "e_#{i}")])
    for t <- [@ta, @tb], do: {t, elem(Reader.read(store, t, 0, 100_000), 1)}
  end

  defp fold(evs_by_topic) do
    evs_by_topic
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.sort_by(&{&1["topic"], &1["seq"]})
    |> Parity.fold()
    |> Projection.dump()
    |> Parity.canonical_json()
  end

  # seq and rowid bookkeeping (ingest counters, event_rowid) legitimately shifts when events are not stored
  defp norm(json) do
    json |> Jason.decode!() |> Map.delete("topic_ingest") |> strip()
  end

  defp strip(m) when is_map(m), do: m |> Map.delete("event_rowid") |> Map.new(fn {k, v} -> {k, strip(v)} end)
  defp strip(l) when is_list(l), do: l |> Enum.map(&strip/1) |> Enum.sort_by(&Jason.encode!/1)
  defp strip(x), do: x

  setup do
    # the shipped default is on; these tests start from off and flip it per topic
    :persistent_term.put({Flags, :status_dedupe}, %{default: false, topics: MapSet.new()})
    on_exit(fn -> :persistent_term.put({Flags, :status_dedupe}, %{default: true, topics: MapSet.new()}) end)
    :ok
  end

  test "flag off stores duplicates, flag on drops them, folded state is equal", %{tmp_dir: dir} do
    pairs = {:big, 500} |> Parity.events() |> remap() |> doubled()
    dups = Enum.count(pairs, fn {_, e} -> match?("e_dup_" <> _, e["id"]) and is_binary(e["node"]) end)
    assert dups > 20

    off = load(start(dir, "off.db"), pairs)
    s_on = start(dir, "on.db")
    for t <- [@ta, @tb], do: :ok = Flags.set(:status_dedupe, t, true, s_on)
    on = load(s_on, pairs)

    n = fn l -> l |> Enum.map(&length(elem(&1, 1))) |> Enum.sum() end
    assert n.(off) - n.(on) == dups
    assert norm(fold(off)) == norm(fold(on))
  end

  test "an event of the same node in between keeps the next equal status", %{tmp_dir: dir} do
    s = start(dir, "x.db")
    :ok = Flags.set(:status_dedupe, @ta, true, s)

    st = fn id, p ->
      %{"id" => id, "node" => "n1", "type" => "session.status", "payload" => %{"node" => "n1", "status" => p}}
    end

    other = %{"id" => "o1", "node" => "n1", "type" => "post.created", "payload" => %{"id" => "p", "node" => "n1"}}
    assert {:ok, [1]} = EventStore.append(s, @ta, [st.("a", "running")])
    assert {:ok, [:deduped]} = EventStore.append(s, @ta, [st.("b", "running")])
    assert Reader.last_seq(s, @ta) == 1
    assert {:ok, [2]} = EventStore.append(s, @ta, [other])
    assert {:ok, [3]} = EventStore.append(s, @ta, [st.("c", "running")])
  end

  defp status(id, node, p),
    do: %{"id" => id, "node" => node, "type" => "session.status", "payload" => %{"node" => node, "status" => p}}

  test "a dropped repeat has no seq and the topic fold never sees it", %{tmp_dir: dir} do
    s = start(dir, "marker.db")
    :ok = Flags.set(:status_dedupe, @ta, true, s)
    assert {:ok, [1]} = EventStore.append(s, @ta, [status("a", "n1", "running")])
    assert {:ok, [:deduped, 2]} = EventStore.append(s, @ta, [status("b", "n1", "running"), status("c", "n2", "idle")])

    topic = %{seq: 1, topic: @ta}
    evs = [status("b", "n1", "running"), status("c", "n2", "idle")]
    assert [%{"id" => "c", "seq" => 2}] = Append.fresh(topic, evs, [:deduped, 2])
    assert [] = Append.fresh(topic, evs, [:deduped, :deduped])
  end

  test "a failed batch keeps the seq and status caches: later seqs stay contiguous with the store", %{tmp_dir: dir} do
    s = start(dir, "failed.db")
    :ok = Flags.set(:status_dedupe, @ta, true, s)
    assert {:ok, [1]} = EventStore.append(s, @ta, [status("a", "n1", "running")])

    Application.put_env(:polianka, :test_disk_writer, fn -> {:error, :injected_disk_failure} end)
    on_exit(fn -> Application.delete_env(:polianka, :test_disk_writer) end)
    assert {:error, _} = EventStore.append(s, @ta, [status("x", "n1", "idle")])
    Application.delete_env(:polianka, :test_disk_writer)

    # the rolled back "idle" must not have touched the cache: "running" is still a repeat
    assert {:ok, [:deduped]} = EventStore.append(s, @ta, [status("b", "n1", "running")])
    assert {:ok, [2]} = EventStore.append(s, @ta, [status("c", "n1", "idle")])
    assert Reader.last_seq(s, @ta) == 2
  end

  test "replaying the stored log gives the state the live fold had, deduped or not", %{tmp_dir: dir} do
    s = start(dir, "replay.db")
    :ok = Flags.set(:status_dedupe, @ta, true, s)
    evs = [status("a", "n1", "running"), status("b", "n1", "running"), status("c", "n1", "idle")]

    live =
      Enum.flat_map(evs, fn e ->
        {:ok, [seq]} = EventStore.append(s, @ta, [e])
        if is_integer(seq), do: [Map.merge(e, %{"seq" => seq, "topic" => @ta})], else: []
      end)

    {:ok, stored} = Reader.read(s, @ta, 0, 100)
    assert Enum.map(live, & &1["id"]) == Enum.map(stored, & &1["id"])
    assert Enum.map(live, & &1["seq"]) == [1, 2]
    assert norm(fold([{@ta, live}])) == norm(fold([{@ta, stored}]))
  end
end
