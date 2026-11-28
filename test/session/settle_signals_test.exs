defmodule Polianka.Session.SettleSignalsTest do
  @moduledoc "The turn-end settle signals read the disk in a task with a deadline: a stalled disk cannot freeze the session process."
  use ExUnit.Case, async: false

  alias Polianka.Session.Server

  setup do
    on_exit(fn -> Application.delete_env(:polianka, :test_topic_folder_delay_ms) end)
    :ok
  end

  @tag :tmp_dir
  test "a report.json written this run makes the settle final", %{tmp_dir: dir} do
    sdir = Path.join([dir, ".pi"])
    File.mkdir_p!(sdir)
    File.write!(Path.join(sdir, "hub.json"), "{}")
    rdir = Path.join([dir, "dev", "sessions", "settle-test"])
    File.mkdir_p!(rdir)
    File.write!(Path.join(rdir, "report.json"), "{}")

    d = %{id: "s_settle_a", topic: "settle-test", cwd: dir, name: "settle-test"}
    started = System.system_time(:millisecond) - 60_000
    assert %{"final_report" => true, "watches" => 0} = Server.settle_signals(d, started)
  end

  @tag :tmp_dir
  test "a stalled topic lookup is cut off at the deadline instead of blocking the caller", %{tmp_dir: dir} do
    Application.put_env(:polianka, :test_topic_folder_delay_ms, 30_000)
    d = %{id: "s_settle_b", topic: "settle-test", cwd: dir, name: "settle-test"}

    t0 = System.monotonic_time(:millisecond)
    signals = Server.settle_signals(d, 0)
    took = System.monotonic_time(:millisecond) - t0

    assert signals == %{"final_report" => false, "watches" => 0}
    assert took >= 1_400 and took < 5_000, "settle_signals took #{took} ms"
  end
end
