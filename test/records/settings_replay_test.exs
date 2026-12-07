defmodule Polianka.Records.SettingsReplayTest do
  # Lane B gate: quint traces of recs.qnt (CRASH_POINTS scenario: relaunch and node restart faults) replayed
  # against the session_settings path on a real topic edge (Polianka.Test.SettingsEdge): a pick is the real
  # set_model command, a connect is the real HostDeps.connected hold, applyCfg is one reconciler pass (inline, so
  # each step is deterministic) and a turn is only allowed while the hold is released and the harness runs the
  # wanted model. Props NoWrongModelTurn and CfgConverges. The model has anonymous steps, so the mapping reads what
  # changed between states.
  #
  # Fixtures: `quint run recs.qnt --mbt --out-itf=... --seed=7 --invariants NoWrongModelTurn CfgConverges`
  # with CRASH_POINTS=true, trimmed to the fields below. Trace 0: pick while down, connect, relaunch. Trace 2:
  # a pick lands while the session is starting (issue row 6). Trace 3: a pick on a running session.
  # More traces: set QUINT_TRACES=<dir of itf.json> (tag :replay; see test "every trace in QUINT_TRACES").
  use ExUnit.Case, async: false

  import Polianka.Test.SettingsEdge, only: [mode!: 2, status!: 1, pick: 2, wait_until: 1]
  alias Polianka.Edge.Runtime.HostDeps
  alias Polianka.Records.{Monitors, Settings, Store, Switch}
  alias Polianka.Records.Monitors.Log
  alias Polianka.Records.Settings.Reconciler, as: SettingsRec
  alias Polianka.Test.QuintReplay, as: R
  alias Polianka.Test.SettingsEdge.Harness

  @kind "session_settings"
  @sid "s1"
  @topic "t1"
  @models ~w(claude-haiku-5-5 claude-sonnet-5-5 claude-opus-4-7)
  @fixtures Enum.map([0, 2, 3], &Path.expand("fixtures/settings_cfg_#{&1}.itf.json", __DIR__))

  setup do
    ctx = Polianka.Test.SettingsEdge.start()
    mode!(ctx.store, "new")
    # stands in for the runner: on_connected needs it alive; the passes run inline below, one per applyCfg step
    sink = spawn(fn -> Process.sleep(:infinity) end)
    Process.register(sink, Settings.runner())
    on_exit(fn -> Process.exit(sink, :kill) end)
    status!("live")
    # lane I's monitor log (memory only): breaches of NoWrongModelTurn count here, and must stay zero
    Log.open(nil, 86_400_000)
    Log.clear()
    Process.put(:replay, %{ref: nil, released: false, wrong: 0})
    ctx
  end

  defp model(i), do: Enum.at(@models, rem(i, 3))

  defp mapping do
    drive = &drive/1
    %{actions: Map.new(~w(init step go fault), &{&1, drive}), project: &project/1, observe: &observe/1}
  end

  for {path, i} <- Enum.with_index(@fixtures) do
    test "trace #{i} replays: no turn before seen names the wanted version", ctx do
      assert :ok = R.run(unquote(path), mapping(), ctx)
    end
  end

  @tag :replay
  @tag timeout: :infinity
  test "every trace in QUINT_TRACES replays", ctx do
    dir = System.get_env("QUINT_TRACES") || flunk("set QUINT_TRACES to a directory of itf.json traces")
    files = dir |> Path.join("*.itf.json") |> Path.wildcard() |> Enum.sort()
    assert files != []

    for f <- files do
      reset(ctx)
      assert {f, :ok} == {f, R.run(f, mapping(), ctx)}
    end

    IO.puts("replayed #{length(files)} traces")
  end

  test "a turn while the hold is up is caught at that step", ctx do
    states = R.load!(Enum.at(@fixtures, 1))
    # the first appear (cfgSeen 0, daemons 1) also runs a turn: the session is still held
    i = Enum.find_index(states, &(&1["s"]["daemons"] == 1))
    bad = List.update_at(states, i, fn st -> update_in(st, ["s", "modelGot", 1], &(&1 + 1)) end)

    assert {:error, %{index: ^i, reason: :mismatch, expected: %{wrong: 0}, actual: %{wrong: 1}}} =
             R.run(Enum.take(bad, i + 1), mapping(), ctx)
  end

  test "the monitor catches a prompt let out between a pick and its seen", ctx do
    connect()
    want(ctx, 1)
    pass(ctx.store)
    probe(1)
    assert Process.get(:replay).monitor == %{wrong_open: 0, seen_lies: 0}

    # a later pick: held until its pass; lifting the gate early (a broken gate) lets a prompt run on the old model
    want(ctx, 2)
    probe(2)
    assert Process.get(:replay).monitor.wrong_open == 0
    Settings.ungate(@sid, :all)
    probe(2)
    assert Process.get(:replay).monitor.wrong_open == 1
    assert Log.counts(86_400_000)["NoWrongModelTurn"] == 1
  end

  # a fresh record and session for the next trace (same edge)
  defp reset(ctx) do
    drop_session()
    flush()
    Log.clear()
    Process.put(:replay, %{ref: nil, released: false, wrong: 0, base: R.wanted_version(ctx.store, @kind, @sid) || 0})
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  # ---- the mapping ----

  def drive(%{prev: nil, next: %{"s" => n}, ctx: ctx}) do
    want(ctx, n["cfgWant"])
    []
  end

  def drive(%{prev: %{"s" => p}, next: %{"s" => n}, action: action, ctx: ctx}) do
    # the session went away (node restart, kill): its hold goes with it
    if p["daemons"] > 0 and n["daemons"] == 0, do: drop_session()
    if connect?(p, n, action), do: connect()
    if n["cfgWant"] != p["cfgWant"], do: want(ctx, n["cfgWant"])
    if n["cfgSeen"] != p["cfgSeen"] and n["cfgSeen"] == n["cfgWant"], do: pass(ctx.store)
    if turns(n) > turns(p), do: turn(n["cfgWant"])
    probe(n["cfgWant"])
    []
  end

  # a pick through the real command (op set_model on the edge)
  defp want(ctx, i), do: %{"accepted" => true} = pick(ctx.rt, model(i))

  # a connect: a new session appeared, or a relaunch reset what it has seen
  defp connect?(p, n, action),
    do: n["daemons"] > 0 and n["cfgSeen"] == 0 and (p["daemons"] == 0 or p["cfgSeen"] != 0 or action == "fault")

  # a turn: wrong unless the hold was released and the harness runs the wanted model
  defp turn(i) do
    collect()
    st = Process.get(:replay)
    ok? = st.released and Harness.state().model == model(i)
    if not ok?, do: wrong_turn(st, "turn")
  end

  # the monitor, every step: a prompt arriving now (between a pick and its seen too) must not run on another model.
  # Delivery is open when the connect hold is released and no pick gate is up (what the session server checks).
  # Also counts seen that says ok at the wanted version while the harness runs something else.
  defp probe(i) do
    collect()
    st = Process.get(:replay)

    if st.ref do
      runs = Harness.state().model
      open? = st.released and not Settings.gated?(@sid)
      pair = Store.pair(Polianka.Records.Settings.store(nil), @kind, @sid)
      lie? = Store.caught_up?(pair) and pair.seen.state == "ok" and runs != model(i)
      m = Map.get(st, :monitor, %{wrong_open: 0, seen_lies: 0})
      if open? and runs != model(i), do: Monitors.breach("NoWrongModelTurn", @topic, %{session: @sid, at: "probe"})
      m = %{m | wrong_open: m.wrong_open + if(open? and runs != model(i), do: 1, else: 0)}
      m = %{m | seen_lies: m.seen_lies + if(lie?, do: 1, else: 0)}
      Process.put(:replay, Map.put(st, :monitor, m))
    end
  end

  defp wrong_turn(st, at) do
    Monitors.breach("NoWrongModelTurn", @topic, %{session: @sid, at: at})
    Process.put(:replay, %{st | wrong: st.wrong + 1})
  end

  defp turns(s), do: s["modelGot"] |> Map.values() |> Enum.sum()

  defp connect do
    drop_session()
    ref = HostDeps.connected(@sid, :reused)
    wait_until(fn -> match?(%{hold: {_, ^ref}}, Settings.live(@sid)) end)
    Process.put(:replay, %{Process.get(:replay) | ref: ref, released: false})
  end

  defp drop_session do
    if live = Settings.live(@sid), do: :ets.delete_object(:polianka_records_settings_live, {@sid, live})
    Process.put(:replay, %{Process.get(:replay) | ref: nil, released: false})
  end

  # one runner pass, inline: fetch -> reconcile -> finish (finish writes seen and releases the hold)
  defp pass(store) do
    key = {@kind, @sid}
    {:ok, actual} = SettingsRec.fetch(key, nil)
    item = Store.pair(store, @kind, @sid)
    result = SettingsRec.reconcile(item, {:ok, actual}, nil)
    assert {:ok, _} = SettingsRec.finish(item, result, %{store: store, writer: Switch.owner(@topic), key: key})
  end

  defp collect do
    st = Process.get(:replay)

    receive do
      {:model_hold_done, ref} when ref == st.ref -> Process.put(:replay, %{st | released: true})
    after
      0 -> :ok
    end
  end

  def project(%{"s" => s}) do
    up = s["daemons"] > 0

    %{
      want_v: s["cfgWant"],
      seen_ok: up and s["cfgSeen"] == s["cfgWant"],
      # cfgSeen is 0 after every connect until applyCfg: nonzero means the connect's hold was released
      released: up and s["cfgSeen"] != 0,
      wrong: s["wrongTurns"],
      monitor: %{wrong_open: 0, seen_lies: 0},
      # lane I's monitors (Polianka.Records.Monitors): the breach log and every records check over the store
      monitors: %{breaches: 0, violations: []}
    }
  end

  def observe(%{store: store}) do
    collect()
    st = Process.get(:replay)
    pair = Store.pair(store, @kind, @sid)
    epoch = st.ref && inspect(st.ref)

    %{
      want_v: (R.wanted_version(store, @kind, @sid) || 0) - Map.get(st, :base, 0),
      seen_ok: epoch != nil and Store.caught_up?(pair) and pair.seen.state == "ok" and pair.seen.data["epoch"] == epoch,
      released: epoch != nil and st.released,
      wrong: st.wrong,
      monitor: Map.get(st, :monitor, %{wrong_open: 0, seen_lies: 0}),
      monitors: %{
        breaches: Map.get(Log.counts(86_400_000), "NoWrongModelTurn", 0),
        violations: Monitors.violations(store)
      }
    }
  end
end
