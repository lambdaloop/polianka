defmodule Polianka.BlobsTest do
  use ExUnit.Case, async: true
  alias Polianka.{Blobs, EventStore}

  @moduletag :tmp_dir

  test "put/get/exists, content addressed, index row written once", %{tmp_dir: dir} do
    {:ok, s} =
      EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil)

    bytes = :binary.copy("hello blob ", 1000)
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    assert {:ok, ^sha} = Blobs.put(bytes, store: s, mime: "text/plain")
    assert {:ok, ^sha} = Blobs.put(bytes, store: s, mime: "text/plain")
    assert Blobs.exists?(sha, store: s)
    assert {:ok, ^bytes} = Blobs.get(sha, store: s)
    path = Blobs.path(Path.join(dir, "blobs"), sha)
    assert File.stat!(path).size < byte_size(bytes)

    assert {:ok, [[n, b, "text/plain"]]} =
             Polianka.EventStore.Reader.q(s, "SELECT count(*), bytes, mime FROM blobs", [], 5_000)

    assert {n, b} == {1, byte_size(bytes)}
    refute Blobs.exists?(String.duplicate("0", 64), store: s)
  end
end
