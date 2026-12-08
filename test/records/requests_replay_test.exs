defmodule Polianka.Records.RequestsReplayTest do
  @moduledoc """
  Replays lane E land traces of `dev/sessions/records-build/quint/recs.qnt` (scenario crash_points) against the
  records store: a land request moves new -> running (step merging) -> merged -> done, or ends failed, and the
  store must agree with the model after every step (LandsRecorded, NoLostLand).
  """
  use ExUnit.Case, async: true
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit
  alias Polianka.Records.{Record, Store}
  alias Polianka.Records.Requests.Land
  alias Polianka.Test.QuintReplay

  @fixtures Path.expand("fixtures", __DIR__)
  @owner "node:t1"

  defp land(state), do: Map.get(state["s"]["landSt"], 1, "none")
  defp merged?(state), do: MapSet.member?(state["s"]["merged"], 1)

  # The model's actions are generic ("go", "step"), so the ops come from what changed for land 1.
  defp ops(%{prev: nil}), do: []

  defp ops(%{prev: prev, next: next}) do
    created =
      if land(prev) == "none" and land(next) != "none",
        do: [{"manager:m1", {:request, "land", "1", %{topic: "t1", owner: @owner, data: %{"tree" => "w1"}}}}],
        else: []

    running =
      if land(next) == "running" and land(prev) in ["none", "new"],
        do: [{@owner, {:advance, "land", "1", "running", %{data: %{"step" => "merging"}}}}],
        else: []

    merged =
      if merged?(next) and not merged?(prev),
        do: [{@owner, {:advance, "land", "1", "running", %{data: %{"step" => "merged"}}}}],
        else: []

    final =
      if land(next) in ["done", "failed"] and land(prev) != land(next),
        do: [{@owner, {:advance, "land", "1", land(next), %{reason: land(next)}}}],
        else: []

    created ++ running ++ merged ++ final
  end

  defp mapping do
    step = &ops/1

    %{
      actions: Map.new(~w(init go step fault), &{&1, step}),
      project: fn state -> %{land: land(state), merged: merged?(state)} end,
      observe: fn ctx ->
        rec = Store.get(ctx.store, "land", "1", "request")

        %{
          land: if(rec, do: rec.state, else: "none"),
          merged: rec != nil and rec.data["step"] in ["merged", "removed"]
        }
      end
    }
  end

  defmodule ReplayWorld do
    @moduledoc "Land effects for replay: the check or the merge fails when the trace's land ends failed."
    def check(_d), do: if(Process.get(:replay_fail) == :check, do: {:error, "dirty"}, else: {:ok, %{"tip" => "t"}})
    def merged?(_d), do: Process.get(:replay_main, false)

    def merge(_d) do
      if Process.get(:replay_fail) == :merge do
        {:error, "conflict"}
      else
        Process.put(:replay_main, true)
        {:ok, %{"sha" => "s"}}
      end
    end

    def removed?(_d), do: false
    def remove(_d), do: :ok
  end

  # The same traces, but every owner step is the real `Land` reconciler (its passes run in the test process with
  # the replay world) until the store shows the model's next state: the step machine is what the model checked.
  defp reconciler_ops(%{prev: nil}), do: []

  defp reconciler_ops(%{prev: prev, next: next, ctx: ctx}) do
    if land(prev) == "none" and land(next) != "none" do
      {:ok, _} = Land.submit(ctx.store, "manager:m1", "t1", "1", %{"name" => "w1", "repo" => "r"})
    end

    if land(next) == "failed" and land(prev) != "failed",
      do: Process.put(:replay_fail, if(land(prev) in ["none", "new"], do: :check, else: :merge))

    passes(ctx.store, %{land: land(next), merged: merged?(next)}, 6)
    []
  end

  defp passes(store, want, n) do
    r = Store.get(store, "land", "1", "request")

    if n == 0 or r == nil or observed(r) == want or Record.final?(r) do
      :ok
    else
      state = %{store: store, owner: @owner, fx: ReplayWorld}
      Land.finish(r, Land.reconcile(r, :deferred, state), %{store: store, writer: @owner, key: {"land", "1"}})
      passes(store, want, n - 1)
    end
  end

  defp observed(rec), do: %{land: rec.state, merged: rec.data["step"] in ["merged", "removed"]}

  for name <- ~w(lane_e_land_done lane_e_land_failed) do
    test "replays #{name} through the Land reconciler" do
      store = start_store(:event_store)
      m = %{mapping() | actions: Map.new(~w(init go step fault), &{&1, fn st -> reconciler_ops(st) end})}
      assert :ok = QuintReplay.run(Path.join(@fixtures, unquote(name) <> ".itf.json"), m, %{store: store})
    end
  end

  for name <- ~w(lane_e_land_done lane_e_land_failed) do
    test "replays #{name}" do
      store = start_store(:event_store)
      path = Path.join(@fixtures, unquote(name) <> ".itf.json")
      assert :ok = QuintReplay.run(path, mapping(), %{store: store})
    end
  end

  # c14 section 3 item 3: QUINT_TRACES=<dir of recs.qnt traces, or of scenario dirs>, both mappings
  @tag :replay
  @tag timeout: :infinity
  test "every trace in QUINT_TRACES replays" do
    rec = %{mapping() | actions: Map.new(~w(init go step fault), &{&1, fn st -> reconciler_ops(st) end})}

    failures =
      QuintReplay.corpus(__MODULE__, "QUINT_TRACES", fn f ->
        states = QuintReplay.load!(f)
        Process.delete(:replay_fail)
        Process.delete(:replay_main)

        with :ok <- QuintReplay.run(states, mapping(), %{store: start_store()}),
             do: QuintReplay.run(states, rec, %{store: start_store()})
      end)

    assert failures == []
  end

  test "a done land in the trace was merged first (NoLostLand)" do
    states = QuintReplay.load!(Path.join(@fixtures, "lane_e_land_done.itf.json"))
    done = Enum.find_index(states, &(land(&1) == "done"))
    assert done
    assert merged?(Enum.at(states, done))
  end
end
