defmodule Polianka.Persist.LatestTest do
  use ExUnit.Case, async: false
  alias Polianka.Persist.Latest
  alias Polianka.Persist.Latest.Index

  setup do
    dir = Path.join(System.tmp_dir!(), "latest-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, state_file: Path.join(dir, "state.json")}
  end

  test "flush makes the newest of a burst of saves durable", %{state_file: file} do
    w = Latest.new(file, :test)
    w = Enum.reduce(1..200, w, fn i, acc -> Latest.put(acc, "v#{i}") end)
    assert :ok = Latest.flush(w)
    assert File.read!(file) == "v200"
  end

  test "a killed owner's earlier saves are still written", %{state_file: file} do
    parent = self()

    owner =
      spawn(fn ->
        w = Latest.new(file, :test)
        send(parent, {:writer, w})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:writer, w}, 5_000
    Latest.put(w, "last")
    Process.exit(owner, :kill)
    assert :ok = Latest.settle(file, 5_000)
    assert File.read!(file) == "last"
  end

  test "settle does not wait while the previous owner is alive", %{state_file: file} do
    parent = self()

    owner =
      spawn(fn ->
        _ = Latest.new(file, :test)
        send(parent, :ready)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :ready, 5_000
    assert :ok = Latest.settle(file, 50)
    send(owner, :stop)
  end

  test "settle on a file nobody wrote returns at once", %{state_file: file} do
    assert :ok = Latest.settle(file <> ".never", 50)
  end

  test "B122: the index forgets a file once its writer has exited", %{state_file: file} do
    parent = self()

    owner =
      spawn(fn ->
        w = Latest.new(file, :test)
        send(parent, {:writer, w})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:writer, w}, 5_000
    assert {pid, _} = Index.get(file)
    assert pid == w.pid
    Process.exit(owner, :kill)

    Polianka.TestWait.until(fn -> Index.get(file) == nil end)
  end
end
