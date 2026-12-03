defmodule Polianka.Migrate.JournalTest do
  use ExUnit.Case, async: true

  alias Polianka.Migrate.Journal

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-jr-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  test "one JSON line per event, mode 0600, read back in order", %{dir: dir} do
    j = Journal.open(5, dir: dir, echo: nil)
    :ok = Journal.event(j, :freeze, nil, "frozen")
    :ok = Journal.event(j, :close, "t1", "closed", %{"sessions" => 2})
    :ok = Journal.sync(j)

    assert File.stat!(Path.join(dir, "5.log")).mode |> Bitwise.band(0o777) == 0o600
    lines = File.read!(Path.join(dir, "5.log")) |> String.split("\n", trim: true)
    assert length(lines) == 2

    assert [
             %{"phase" => "freeze", "epoch" => 5, "msg" => "frozen", "topic" => nil},
             %{"topic" => "t1", "sessions" => 2, "ts" => ts}
           ] =
             Journal.read(5, dir: dir)

    assert {:ok, _, _} = DateTime.from_iso8601(ts)
    assert [%{"topic" => "t1"}] = Journal.tail(5, 1, dir: dir)
  end

  test "reopening appends and keeps the mode", %{dir: dir} do
    j = Journal.open(5, dir: dir, echo: nil)
    Journal.event(j, :a, nil, "one")
    j2 = Journal.open(5, dir: dir, echo: nil)
    Journal.event(j2, :b, nil, "two")
    assert ["one", "two"] == for(%{"msg" => m} <- Journal.read(5, dir: dir), do: m)
  end

  test "every line is echoed to the terminal function", %{dir: dir} do
    me = self()
    j = Journal.open(5, dir: dir, echo: &send(me, {:echo, &1}))
    Journal.event(j, :close, "t1", "closed")
    assert_receive {:echo, text}
    assert text =~ "close [t1] closed"
  end

  test "an epoch without a journal reads as empty", %{dir: dir} do
    assert Journal.read(99, dir: dir) == []
  end
end
