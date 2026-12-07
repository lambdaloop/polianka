defmodule Polianka.Records.SettingsPropertyTest do
  # Lane B gate: a seeded random run of the settings runner (started by ReconcilerKit) on a real edge with faults:
  # picks by every path, connects, runner kills, dropped hints (pull only), a refusing harness and stop/start.
  # After every connect: the hold is released only once the harness runs the wanted model and effort
  # (NoWrongModelTurn). At the end: seen ok at the last wanted version and the harness runs it (CfgConverges).
  use ExUnit.Case, async: false

  import Polianka.Test.SettingsEdge, only: [mode!: 2, wait_until: 2]
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.HostDeps
  alias Polianka.Records.{ReconcilerKit, Settings, Store}
  alias Polianka.Test.SettingsEdge
  alias Polianka.Test.SettingsEdge.Harness

  @kind "session_settings"
  @models ~w(claude-opus-4-7 claude-sonnet-5-5 claude-haiku-5-5)
  @levels ~w(low medium high)
  @steps 40

  for seed <- [1, 2, 3, 4], hints <- [:hints, :no_hints] do
    @tag timeout: 120_000
    test "seed #{seed} #{hints}: holds release only on the wanted config, and it converges" do
      run(unquote(seed), unquote(hints))
    end
  end

  defp run(seed, hints) do
    %{rt: rt, store: store} = SettingsEdge.start()
    mode!(store, "new")
    filter = if hints == :no_hints, do: [hint_filter: ReconcilerKit.drop_hints(:all)], else: []
    %{runner: _} = start(store, filter)
    live!()
    :rand.seed(:exsss, {seed, 7, 11})

    for i <- 1..@steps do
      step = Enum.random(~w(pick_op pick_rpc effort connect connect kill refuse stop_start)a)
      do_step(step, %{rt: rt, store: store, i: i})
    end

    Harness.put(refuse: false)
    connect_and_check(store)
    w = Store.get(store, @kind, "s1", "wanted")
    s = ReconcilerKit.await_seen(store, @kind, "s1", w.version)
    assert s.state == "ok", "seed #{seed}: last seen #{inspect(s)}"
    assert runs?(w.data), "seed #{seed}: harness #{inspect(Harness.state())} wanted #{inspect(w.data)}"
  end

  defp start(store, extra) do
    ReconcilerKit.start_runner(
      store,
      [
        reconciler: Polianka.Records.Settings.Reconciler,
        state: nil,
        kinds: [@kind, "topic_settings"],
        name: Settings.runner()
      ] ++
        extra
    )
  end

  defp do_step(:pick_op, ctx),
    do: pick(ctx, %{"op" => "set_model", "node" => "s1", "provider" => "anthropic", "modelId" => Enum.random(@models)})

  defp do_step(:pick_rpc, ctx),
    do:
      pick(ctx, %{
        "op" => "rpc",
        "session" => "s1",
        "rpc" => %{"type" => "set_model", "provider" => "anthropic", "modelId" => Enum.random(@models)}
      })

  defp do_step(:effort, ctx),
    do:
      pick(ctx, %{
        "op" => "rpc",
        "session" => "s1",
        "rpc" => %{"type" => "set_thinking_level", "level" => Enum.random(@levels)}
      })

  defp do_step(:connect, ctx), do: connect_and_check(ctx.store)

  defp do_step(:kill, _ctx) do
    pid = Process.whereis(Settings.runner())
    if pid, do: Process.exit(pid, :kill)
    wait_until(fn -> (p = Process.whereis(Settings.runner())) != nil and p != pid end, 250)
  end

  defp do_step(:refuse, ctx) do
    # the harness refuses for a while: a connect stays held, a pick is wanted but not seen ok
    Harness.put(refuse: true)
    other = Enum.random(@models -- [Harness.state().model])
    pick(ctx, %{"op" => "set_model", "node" => "s1", "provider" => "anthropic", "modelId" => other})
    ref = HostDeps.connected("s1", :reused)
    refute_receive {:model_hold_done, ^ref}, 150
    Harness.put(refuse: false)
    # the runner retries: the next pass applies and releases this connect's hold
    released!(ctx.store, ref)
    assert_wanted_runs(ctx.store)
  end

  defp do_step(:stop_start, ctx) do
    status("stopped")
    do_step(:pick_op, ctx)
    live!()
    connect_and_check(ctx.store)
  end

  defp pick(ctx, c) do
    assert %{"accepted" => true, "record_version" => v} = Runtime.handle(ctx.rt, c), "step #{ctx.i}: #{inspect(c)}"
    assert Store.get(ctx.store, @kind, "s1", "wanted").version >= v
  end

  defp connect_and_check(store) do
    ref = HostDeps.connected("s1", :reused)
    released!(store, ref)
    # released: the session may run a turn now, so the harness must run what is wanted at this moment
    assert_wanted_runs(store)
    s = Store.get(store, @kind, "s1", "seen")
    assert s.state == "ok" and s.data["epoch"] == inspect(ref)
  end

  defp released!(store, ref) do
    receive do
      {:model_hold_done, ^ref} -> :ok
    after
      8_000 ->
        flunk("""
        hold #{inspect(ref)} not released
        live: #{inspect(Settings.live("s1"))}
        gated: #{inspect(Settings.gated?("s1"))} runner: #{inspect(Process.whereis(Settings.runner()))}
        pair: #{inspect(Store.pair(store, @kind, "s1"))}
        harness: #{inspect(Harness.state())} row: #{inspect(SettingsEdge.row())}
        """)
    end
  end

  defp assert_wanted_runs(store) do
    w = Store.get(store, @kind, "s1", "wanted")
    assert runs?(w.data), "harness #{inspect(Harness.state())} wanted v#{w.version} #{inspect(w.data)}"
  end

  defp runs?(data) do
    h = Harness.state()
    model_ok = data["model"] == nil or String.ends_with?(data["model"], h.model)
    effort_ok = data["thinking"] in [nil, h.effort]
    model_ok and effort_ok
  end

  defp live! do
    h = Harness.state()
    status("live", "anthropic/" <> h.model, h.effort)
  end

  defp status(status, model \\ nil, thinking \\ nil) do
    attrs = %{"status" => status}
    attrs = if model, do: Map.merge(attrs, %{"model" => model, "thinking" => thinking}), else: attrs
    HostDeps.adopt("s1", attrs)
    wait_until(fn -> SettingsEdge.row()["status"] == status end, 250)
  end
end
