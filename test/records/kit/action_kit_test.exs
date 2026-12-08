defmodule Polianka.Records.Kit.ActionKitTest do
  # The shared reconciler property on `action` requests. One named fake run host: not async.
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.Requests.Action

  defmodule W do
    @moduledoc "Fake run host: every start is logged, a started child ends ok at its next status check."
    def reset do
      if pid = Process.whereis(__MODULE__), do: Agent.stop(pid)
      {:ok, _} = Agent.start(fn -> %{starts: [], checks: %{}} end, name: __MODULE__)
      :ok
    end

    def starts, do: Agent.get(__MODULE__, &Enum.reverse(&1.starts))

    def start(id, _d) do
      Agent.update(__MODULE__, &%{&1 | starts: [id | &1.starts]})
      {:ok, %{"os_pid" => 4242, "boot_id" => "b0", "start_ticks" => 1, "run" => id}}
    end

    def status(d) do
      Agent.get_and_update(__MODULE__, fn s ->
        n = Map.get(s.checks, d["run"], 0)
        s = put_in(s.checks[d["run"]], n + 1)
        if n == 0, do: {:running, s}, else: {{:done, true, "#{d["name"]} ended"}, s}
      end)
    end

    def last_output_ms(_d), do: nil
  end

  defp adapter do
    %{
      reconciler: Action,
      kinds: ["action"],
      writer: "manager",
      owner: "node:t1",
      setup: fn store ->
        W.reset()
        %{store: store, fx: W}
      end,
      write: fn ctx, slot, n ->
        id = "a#{n}"
        {:ok, _} = Action.submit(ctx.store, "manager", "t1", id, %{"name" => "job#{rem(slot, 100)}"})
        {"action", id}
      end,
      check: fn _ctx ->
        starts = W.starts()
        assert starts == Enum.uniq(starts), "a run was started more than once: #{inspect(starts)}"
      end,
      effects: fn _ctx -> W.starts() end
    }
  end

  # Known gap: a crash or kill between `fx.start` and the `running` write starts the run again on the next pass
  # (`Action.queued/3` has no memory of the start, and `Action.World.start/2` spawns a new child each call). A
  # stale read of the request (still `accepted` after the `running` write) starts it again the same way.
  @tag :known_gap
  property "action requests pass the reconciler kit" do
    check_reconciler(adapter())
  end

  property "action requests pass the kit without a crash between start and its write" do
    adapter = Map.merge(adapter(), %{faults: ~w(crash_fetch crash_finish stale_fetch)a, kill_mid: false})
    check_reconciler(adapter)
  end
end
