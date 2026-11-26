defmodule Polianka.LifecycleTest do
  use ExUnit.Case, async: true
  alias Polianka.{Blobs, EventStore, Lifecycle}
  alias Polianka.EventStore.Reader

  @moduletag :tmp_dir

  defp start(dir) do
    {:ok, pid} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    pid
  end

  defp ev(type, payload \\ %{}), do: %{"type" => type, "payload" => payload}

  defp seed(s) do
    {:ok, _} =
      EventStore.append(s, "t1", [
        ev("msg.user", %{"text" => "hi"}),
        ev("msg.delta", %{"d" => "a"}),
        ev("msg.delta", %{"d" => "b"}),
        ev("msg.done")
      ])

    {:ok, _} = EventStore.append(s, "t2", [ev("msg.user"), ev("run.status", %{"s" => 1})])
  end

  test "transcript_blob writes the topic as one jsonl blob", %{tmp_dir: dir} do
    s = start(dir)
    seed(s)
    assert {:ok, sha, 4} = Lifecycle.transcript_blob(s, "t1")
    assert {:ok, bytes} = Blobs.get(sha, store: s)
    lines = bytes |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    assert Enum.map(lines, & &1["seq"]) == [1, 2, 3, 4]

    assert {:ok, _, 2} = Lifecycle.transcript_blob(s, "t1", match: &(&1["type"] == "msg.delta"))
  end

  test "remove_scratch only when every posted file is in blobs", %{tmp_dir: dir} do
    s = start(dir)
    scratch = Path.join(dir, "scratch")
    File.mkdir_p!(scratch)
    File.write!(Path.join(scratch, "a.png"), "AAA")
    File.write!(Path.join(scratch, "b.txt"), "BBB")
    {:ok, sa} = Blobs.put("AAA", store: s)
    sb = :crypto.hash(:sha256, "BBB") |> Base.encode16(case: :lower)

    assert {:error, {:not_in_blobs, ["b.txt"]}} =
             Lifecycle.remove_scratch(scratch, [{"a.png", sa}, {"b.txt", sb}], store: s)

    assert File.exists?(scratch)
    {:ok, ^sb} = Blobs.put("BBB", store: s)
    assert :ok = Lifecycle.remove_scratch(scratch, [{"a.png", sa}, {"b.txt", sb}], store: s)
    refute File.exists?(scratch)
  end

  test "fold moves old deltas and status events into a blob, idempotently", %{tmp_dir: dir} do
    s = start(dir)
    seed(s)
    blobs = EventStore.info(s).blobs_dir
    GenServer.stop(s)
    db = Path.join(dir, "core.db")
    cutoff = "9999-01-01T00:00:00Z"

    assert {:ok, res} = Lifecycle.fold(db, blobs_dir: blobs, cutoff: cutoff)
    by = Map.new(res, &{&1.topic, &1})
    assert by["t1"].count == 2
    assert by["t2"].count == 1

    assert {:ok, []} = Lifecycle.fold(db, blobs_dir: blobs, cutoff: cutoff)

    s = start(dir)
    assert {:ok, evs} = Reader.read(s, "t1", 0, 10)
    assert Enum.map(evs, & &1["type"]) == ["msg.user", "msg.done"]
    assert {:ok, bytes} = Blobs.get(by["t1"].sha, store: s)
    assert bytes =~ ~s("d":"b")
  end

  test "fold respects the cutoff", %{tmp_dir: dir} do
    s = start(dir)
    seed(s)
    blobs = EventStore.info(s).blobs_dir
    GenServer.stop(s)
    assert {:ok, []} = Lifecycle.fold(Path.join(dir, "core.db"), blobs_dir: blobs)
  end

  test "archive_topic writes a verified zstd segment and removes the rows", %{tmp_dir: dir} do
    s = start(dir)
    seed(s)
    GenServer.stop(s)

    assert {:ok, %{path: path, count: 4}} =
             Lifecycle.archive_topic(Path.join(dir, "core.db"), "t1", Path.join(dir, "archive"))

    assert Enum.map(Lifecycle.read_archive(path), & &1["seq"]) == [1, 2, 3, 4]

    s = start(dir)
    assert {:ok, []} = Reader.read(s, "t1", 0, 10)
    assert {:ok, [_, _]} = Reader.read(s, "t2", 0, 10)
  end

  test "prune_jcode_home keeps the newest N sessions", %{tmp_dir: dir} do
    sessions = Path.join(dir, "home/sessions")
    File.mkdir_p!(sessions)

    for {id, t} <- [{"s_old", 1_000}, {"s_mid", 2_000}, {"s_new", 3_000}] do
      for ext <- [".json", ".journal.jsonl"] do
        p = Path.join(sessions, id <> ext)
        File.write!(p, "#{id}#{ext}")
        File.touch!(p, t)
      end
    end

    assert {:ok, ["s_old"]} = Lifecycle.prune_jcode_home(Path.join(dir, "home"), 2)
    assert Enum.sort(File.ls!(sessions)) == ~w(s_mid.journal.jsonl s_mid.json s_new.journal.jsonl s_new.json)
    z = File.read!(Path.join(dir, "home/sessions-archive/s_old.json.zst"))
    assert EventStore.unzstd(z) == "s_old.json"
  end
end
