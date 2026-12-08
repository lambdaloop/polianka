defmodule Polianka.Records.Kit.ActionKitTest do
  # The shared reconciler property on `action` requests. One named fake run host: not async.
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.Requests.Action

  defmodule W do
    @moduledoc "Fake run host: every start is logged, `find/2` sees it, a child ends ok at its next status check."
    def reset do
      if pid = Process.whereis(__MODULE__), do: Agent.stop(pid)
      {:ok, _} = Agent.start(fn -> %{starts: [], checks: %{}} end, name: __MODULE__)
      :ok
    end

    def starts, do: Agent.get(__MODULE__, &Enum.reverse(&1.starts))

    def start(id, _d) do
      Agent.update(__MODULE__, &%{&1 | starts: [id | &1.starts]})
      {:ok, ident(id)}
    end

    defp ident(id), do: %{"os_pid" => 4242, "boot_id" => "b0", "start_ticks" => 1, "run" => id}

    def find(id, _d) do
      if id in starts(), do: {:ok, ident(id)}, else: :none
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

  # a crash, kill or stale read between `fx.start` and the `running` write must find the run, not start another
  property "action requests pass the reconciler kit" do
    check_reconciler(adapter())
  end
end
