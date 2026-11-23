defmodule Polianka.EventStore.BlobMirrorTest do
  use ExUnit.Case, async: true
  alias Polianka.EventStore
  alias Polianka.EventStore.BlobMirror

  test "a pass copies only blob files the mirror lacks, and remembers them" do
    root = Path.join(System.tmp_dir!(), "pe-bm-#{System.unique_integer([:positive])}")
    src = Path.join(root, "blobs")
    dst = Path.join(root, "mirror")
    on_exit(fn -> File.rm_rf(root) end)
    for {d, f, body} <- [{"ab", "cdef", "one"}, {"12", "3456", "two"}] do
      File.mkdir_p!(Path.join(src, d))
      File.write!(Path.join([src, d, f]), body)
    end
    File.write!(Path.join(src, "ab/x.tmp-1"), "partial")
    File.mkdir_p!(Path.join(dst, "12"))
    File.write!(Path.join(dst, "12/3456"), "two")

    {:mirrored, done, 1, 0} = BlobMirror.pass(src, dst, MapSet.new())
    assert File.read!(Path.join(dst, "ab/cdef")) == "one"
    refute File.exists?(Path.join(dst, "ab/x.tmp-1"))
    assert MapSet.size(done) == 2
    assert {:mirrored, ^done, 0, 0} = BlobMirror.pass(src, dst, done)
  end

  test "backup hours: a list wins over the single hour" do
    assert EventStore.backup_hours(%{backup_hours: [3, 9], backup_hour: 5}) == [3, 9]
    assert EventStore.backup_hours(%{backup_hours: nil, backup_hour: 5}) == [5]
    assert EventStore.backup_hours(%{backup_hours: nil, backup_hour: nil}) == []
  end
end
