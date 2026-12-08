Code.require_file("../session/support/fake_harness.exs", __DIR__)

defmodule Polianka.Records.SettingsGateTest do
  # A pick on a live session holds its delivery until seen names the pick ok (records mode new), on the real session
  # server and a scripted jcode: the prompt sent right after the pick waits, and goes out once the gate lifts.
  use ExUnit.Case, async: false

  alias Polianka.Jcode.Daemon
  alias Polianka.Records.Monitors.Log
  alias Polianka.Records.{ReconcilerKit, Settings, Store}
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Test.FakeHarness

  @kind "session_settings"

  setup do
    store = ReconcilerKit.start_store(:event_store)
    prev = Application.get_env(:polianka, Settings, [])
    Application.put_env(:polianka, Settings, Keyword.merge(prev, store: store))
    on_exit(fn -> Application.put_env(:polianka, Settings, prev) end)
    # stands in for the settings runner: the gate holds only while one is up
    Process.register(self(), Settings.runner())
    %{store: store}
  end

  defp boot do
    id = "gate-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-gate-#{id}")
    run = Path.join(base, "run")
    File.mkdir_p!(Path.join(base, "home"))
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api, [])

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, _} = Supervisor.start(id: id, home: Path.join(base, "home"), run: run, cwd: base, policy: %{})
    wait(fn -> Server.info(id).status == :idle end)
    {id, h}
  end

  defp wait(f, ms \\ 5_000) do
    cond do
      f.() -> true
      ms <= 0 -> flunk("timed out")
      true -> Process.sleep(20) && wait(f, ms - 20)
    end
  end

  defp sends(h), do: for(%{"req" => "send_message"} = f <- FakeHarness.frames(h), do: f)

  defp want!(store, id) do
    {:ok, w} = Store.want(store, "lili", @kind, id, topic: "t1", owner: "node:t1", merge: %{"model" => "x/opus"})
    w.version
  end

  defp seen_ok!(store, id, v),
    do:
      {:ok, _} =
        Store.see(store, "node:t1", @kind, id,
          seen_version: v,
          state: "ok",
          reason: "applied",
          data: %{"model" => "x/opus"}
        )

  test "a prompt right after a pick waits for seen, then goes out", %{store: store} do
    {id, h} = boot()
    v = want!(store, id)
    Settings.gate(id, v)
    assert Settings.gated?(id)

    :ok = Server.send_message(id, "after the pick")
    Process.sleep(150)
    assert sends(h) == []
    assert Server.info(id).status == :idle

    # what the reconciler does once the harness read-back matches: seen ok at the version, then the gate lifts
    seen_ok!(store, id, v)
    Settings.ungate(id, v)
    refute Settings.gated?(id)
    wait(fn -> length(sends(h)) == 1 end)
    assert [%{"content" => "after the pick"}] = sends(h)
  end

  test "an older seen does not lift the gate of a later pick", %{store: store} do
    {id, h} = boot()
    v1 = want!(store, id)
    v2 = want!(store, id)
    Settings.gate(id, v2)
    :ok = Server.send_message(id, "wait for v2")
    Settings.ungate(id, v1)
    Process.sleep(150)
    assert sends(h) == []
    Settings.ungate(id, v2)
    wait(fn -> length(sends(h)) == 1 end)
  end

  test "no gate: delivery is the old path's (nothing held)", %{store: _store} do
    {id, h} = boot()
    refute Settings.gated?(id)
    :ok = Server.send_message(id, "plain")
    wait(fn -> length(sends(h)) == 1 end)
  end

  # VERSIONED_SEEN (recs.qnt gate L127, free L308): no turn before seen names the pick, also with the runner down
  test "the runner gone: the gate still holds until seen names the pick", %{store: store} do
    {id, h} = boot()
    Settings.gate(id, want!(store, id))
    Process.unregister(Settings.runner())
    Log.open(nil, 86_400_000)
    Log.clear()
    assert Settings.gated?(id)
    :ok = Server.send_message(id, "runner down")
    assert Settings.gated?(id)
    assert sends(h) == []
    assert Log.counts(86_400_000)["NoWrongModelTurn"] in [nil, 0]
    # the restarted runner's pass lifts it
    Settings.ungate(id, :all)
    wait(fn -> length(sends(h)) == 1 end)
  end
end
