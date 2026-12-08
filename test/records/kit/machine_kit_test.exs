defmodule Polianka.Records.Kit.MachineKitTest do
  # The shared reconciler property on the machine agent's `release` reconciler, over the fake machine world.
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Machine.{FakeSteps, Release, Sandbox}
  alias Polianka.Records.Store

  @owner "machine:h1"

  # one machine: each slot is a host id wanted by the hub, each write a new version (v<n>)
  defp release_adapter do
    %{
      reconciler: Release,
      kinds: ["release"],
      owner: @owner,
      writer: "hub",
      slots: 1,
      setup: fn store ->
        fake = FakeSteps.new(%{current: "v0", running: "v0", installed: MapSet.new(["v0"])})
        %{store: store, host: "h0", owner: @owner, steps: FakeSteps, fake: fake, follow_retry_ms: 50}
      end,
      write: fn ctx, slot, n ->
        {:ok, _} = Store.want(ctx.store, "hub", "release", "h#{slot}", owner: @owner, data: %{"version" => "v#{n}"})
        {"release", "h#{slot}"}
      end,
      # OneInstallEach (and recs.qnt I4, one restart per release): install, commit and follow run once per version.
      # A trial may run again: a crash between the trial and its stored note repeats it (it only boots a test node).
      check: fn ctx ->
        calls = FakeSteps.calls(ctx.state.fake)

        for {step, v} <- Enum.uniq(calls), step in [:install, :commit, :follow] do
          assert Enum.count(calls, &(&1 == {step, v})) == 1, "#{step} #{v} ran more than once: #{inspect(calls)}"
        end
      end,
      effects: fn ctx -> FakeSteps.calls(ctx.state.fake) end
    }
  end

  # each slot a topic node with a TUI lease; writes want it running, every third one stopped
  defp sandbox_adapter do
    %{
      reconciler: Sandbox,
      kinds: ["sandbox"],
      owner: @owner,
      writer: "hub",
      setup: fn store ->
        fake = FakeSteps.new(%{current: "v1", running: "v1"})
        %{store: store, host: "h1", owner: @owner, steps: FakeSteps, fake: fake, expect_ms: 150}
      end,
      write: fn ctx, slot, n ->
        t = "t#{slot}"
        FakeSteps.node(ctx.state.fake, t, lease: true)
        state = if rem(n, 3) == 2, do: "stopped", else: "running"
        {:ok, _} = Store.want(ctx.store, "hub", "sandbox", t, owner: @owner, topic: t, data: %{"state" => state})
        {"sandbox", t}
      end,
      # SingleDaemon: a topic is never started while its node is up (no start twice without a stop between)
      check: fn ctx ->
        calls = FakeSteps.calls(ctx.state.fake)

        for t <- calls |> Enum.map(&elem(&1, 1)) |> Enum.uniq() do
          ops = for {op, ^t} <- calls, op in [:start, :stop], do: op

          assert ops |> Enum.chunk_every(2, 1, :discard) |> Enum.all?(&(&1 != [:start, :start])),
                 "#{t} started twice without a stop: #{inspect(ops)}"
        end

        assert FakeSteps.get(ctx.state.fake, :max_in_flight) <= 1
      end,
      effects: fn ctx -> FakeSteps.calls(ctx.state.fake) end
    }
  end

  property "machine sandboxes pass the reconciler kit" do
    check_reconciler(sandbox_adapter())
  end

  property "machine releases pass the reconciler kit" do
    check_reconciler(release_adapter())
  end
end
