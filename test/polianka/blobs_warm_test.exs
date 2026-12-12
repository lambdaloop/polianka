defmodule Polianka.BlobsWarmTest do
  use ExUnit.Case, async: false

  alias Polianka.{Blobs, EventStore}
  alias Polianka.Blobs.Derive
  alias Polianka.Blobs.Derive.Warm

  setup do
    dir = PoliankaWeb.Fixtures.tmp_dir!("pe_warm")
    name = :warm_test_store

    start_supervised!(
      {EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    on_exit(fn -> File.rm_rf(dir) end)
    %{store: name}
  end

  defp warm(store, opts \\ []) do
    me = self()
    run = fn sha, kind, _mime, _store -> send(me, {:ran, sha, kind, self()}) end
    name = :warm_test_queue
    base = [name: name, store: store, pace_ms: 0, first_ms: :off, run: run]
    start_supervised!({Warm, Keyword.merge(base, opts)}, id: name)
    name
  end

  defp note(name, sha, mime, store), do: GenServer.cast(name, {:note, sha, mime, store})
  defp blob(store, mime), do: elem(Blobs.put(:crypto.strong_rand_bytes(300), store: store, mime: mime), 1)

  test "an image gets a thumbnail, a video a poster and a stream, anything else nothing" do
    assert Warm.kinds_for("image/png") == ["thumb480"]
    assert Warm.kinds_for("video/mp4") == ["poster", "stream"]
    assert Warm.kinds_for("text/plain") == []
    assert Warm.kinds_for(nil) == []
  end

  test "a new blob is derived at once, a video in two kinds", %{store: s} do
    w = warm(s)
    sha = blob(s, "video/mp4")
    note(w, sha, "video/mp4", s)

    assert_receive {:ran, ^sha, "poster", _}
    assert_receive {:ran, ^sha, "stream", _}
  end

  test "the newest note goes first and the rest wait their turn", %{store: s} do
    me = self()
    [a, b, c] = for _ <- 1..3, do: blob(s, "image/png")

    run = fn sha, kind, _, _ ->
      send(me, {:ran, sha, kind, self()})
      if sha == a, do: receive(do: (:go -> :ok))
    end

    w = warm(s, run: run)
    note(w, a, "image/png", s)
    assert_receive {:ran, ^a, "thumb480", task}
    note(w, b, "image/png", s)
    note(w, c, "image/png", s)
    send(task, :go)

    assert_receive {:ran, ^c, "thumb480", _}
    assert_receive {:ran, ^b, "thumb480", _}
  end

  test "a blob that is not on this disk, or already has its derivative, is skipped", %{store: s} do
    w = warm(s)
    {:ok, bdir} = Blobs.blobs_dir(store: s)
    done = blob(s, "image/png")
    out = Path.join([Derive.derived_dir(bdir), binary_part(done, 0, 2), done <> ".thumb480"])
    File.mkdir_p!(Path.dirname(out))
    File.write!(out, "x")
    gone = String.duplicate("ab", 32)
    last = blob(s, "image/png")

    note(w, done, "image/png", s)
    note(w, gone, "image/png", s)
    note(w, last, "image/png", s)

    assert_receive {:ran, ^last, "thumb480", _}
    refute_received {:ran, ^done, _, _}
    refute_received {:ran, ^gone, _, _}
  end

  test "a backfill walks the blob index from the newest row to the oldest", %{store: s} do
    shas = for _ <- 1..4, do: blob(s, "image/png")
    _text = blob(s, "text/plain")

    warm(s, first_ms: 0)

    got =
      Enum.map(1..4, fn _ ->
        assert_receive {:ran, sha, "thumb480", _}
        sha
      end)

    assert got == Enum.reverse(shas)
    refute_receive {:ran, _, _, _}, 200
  end
end
