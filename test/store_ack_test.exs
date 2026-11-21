defmodule Polianka.StoreAckTest do
  use ExUnit.Case, async: false
  alias Polianka.Store

  setup do
    path = Path.join(System.tmp_dir!(), "pe-store-#{System.unique_integer([:positive])}.db")
    pid = start_supervised!({Store, path: path})
    on_exit(fn -> for f <- [path, path <> "-wal", path <> "-shm"], do: File.rm(f) end)
    {:ok, pid: pid}
  end

  test "a restarted session (new incarnation) never collides with its earlier rows" do
    Store.append("s", "inc1", 1, ~s({"a":1}))
    Store.append("s", "inc1", 2, ~s({"a":2}))
    assert_receive {:stored, "s", "inc1", seqs}, 1000
    assert Enum.sort(seqs) == [1, 2]
    # same seq numbers again after a restart: stored, not ignored
    Store.append("s", "inc2", 1, ~s({"b":1}))
    assert_receive {:stored, "s", "inc2", [1]}, 1000
    assert Store.count("s") == 3
    # a resend of the same key is idempotent
    Store.append("s", "inc2", 1, ~s({"b":1}))
    assert_receive {:stored, "s", "inc2", [1]}, 1000
    assert Store.count("s") == 3
  end

  test "acks list exact seqs, so a gap is never acked" do
    Store.append("g", "i", 1, "{}")
    Store.append("g", "i", 3, "{}")
    assert_receive {:stored, "g", "i", seqs}, 1000
    assert Enum.sort(seqs) == [1, 3]
    refute 2 in seqs
  end
end
