defmodule Polianka.Blobs.GcZstdTest do
  @moduledoc """
  Payloads over 256 B are stored zstd-compressed (enc `z`); a blob referenced only from such a payload
  looked unreferenced to GC because the sha regex ran over the compressed bytes.
  """
  use ExUnit.Case, async: false
  alias Polianka.{Blobs.Gc, EventStore, Flags}

  @moduletag :tmp_dir
  @topic "t_gcz"
  @sha String.duplicate("ab", 32)

  setup %{tmp_dir: dir} do
    :persistent_term.put({Flags, :payload_zstd}, %{default: true, topics: MapSet.new()})

    {:ok, s} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    {:ok, store: s}
  end

  test "a sha that appears only inside a zstd payload is referenced", %{store: s} do
    payload = %{"pad" => String.duplicate("x", 2_000), "file" => %{"sha256" => @sha}}
    {:ok, _} = EventStore.append(s, @topic, [%{"type" => "a.x", "payload" => payload}])

    assert [["z"]] = elem(EventStore.pool_read(s, "SELECT enc FROM events WHERE topic = '#{@topic}'", [], 5_000), 1)
    assert MapSet.member?(Gc.referenced(s), @sha)
  end

  test "plain payloads and plain text still count" do
    assert MapSet.member?(Gc.shas("see " <> String.upcase(@sha), MapSet.new()), @sha)
    assert Gc.shas(42, MapSet.new()) == MapSet.new()
  end

  test "a value that looks like zstd but does not decode refuses the GC" do
    bad = <<0x28, 0xB5, 0x2F, 0xFD>> <> "not a frame"
    assert_raise RuntimeError, ~r/refusing to GC/, fn -> Gc.shas(bad, MapSet.new()) end
  end

  test "a blob uploaded again counts as fresh for the age guard", %{store: s} do
    {:ok, sha} = Polianka.Blobs.put("same bytes", store: s)
    {:ok, dir} = Polianka.Blobs.blobs_dir(store: s)
    path = Polianka.Blobs.path(dir, sha)
    old = System.os_time(:second) - 40 * 86_400
    File.touch!(path, old)
    assert Enum.any?(Gc.run(store: s, min_age_days: 30).candidates, &(&1.sha == sha))

    {:ok, ^sha} = Polianka.Blobs.put("same bytes", store: s)
    refute Enum.any?(Gc.run(store: s, min_age_days: 30).candidates, &(&1.sha == sha))
  end
end
