defmodule Polianka.Records.Kit.RequestsKitTest do
  # The shared reconciler property on the topic request kinds (land, prune, spawn, handoff, adhoc) and on the
  # `session_run` wanted kind, each against a fake world. The fakes are named processes: not async.
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.{Requests, Store}
  alias Polianka.Records.Requests.{Adhoc, Handoff, Land, Prune, SessionRun, Spawn}

  defmodule World do
    @moduledoc "One fake world for every kind: a log of effects and a map of facts."
    def reset do
      if pid = Process.whereis(__MODULE__), do: Agent.stop(pid)
      {:ok, _} = Agent.start(fn -> %{log: [], facts: %{}} end, name: __MODULE__)
      :ok
    end

    def log(e), do: Agent.update(__MODULE__, &%{&1 | log: [e | &1.log]})
    def log, do: Agent.get(__MODULE__, &Enum.reverse(&1.log))
    def put(k, v), do: Agent.update(__MODULE__, &put_in(&1.facts[k], v))
    def fact(k), do: Agent.get(__MODULE__, & &1.facts[k])
    def facts, do: Agent.get(__MODULE__, & &1.facts)

    # each effect once: the same effect logged twice is a second side effect
    def dups(tag), do: for({^tag, x} <- log(), reduce: %{}, do: (acc -> Map.update(acc, x, 1, &(&1 + 1))))
  end

  defmodule LandFx do
    @moduledoc false
    alias Polianka.Records.Kit.RequestsKitTest.World
    def check(d), do: {:ok, %{"tip" => "tip-" <> d["branch"]}}
    def merged?(d), do: World.fact({:merged, d["branch"]}) == true

    def merge(d) do
      World.log({:merge, d["branch"]})
      World.put({:merged, d["branch"]}, true)
      {:ok, %{"sha" => "sha-" <> d["branch"]}}
    end

    def removed?(d), do: World.fact({:removed, d["branch"]}) == true

    def remove(d) do
      World.log({:remove, d["branch"]})
      World.put({:removed, d["branch"]}, true)
      :ok
    end
  end

  defmodule PruneFx do
    @moduledoc false
    alias Polianka.Records.Kit.RequestsKitTest.World
    def gone?(d), do: World.fact({:pruned, d["name"]}) == true

    def remove(d) do
      World.log({:prune, d["name"]})
      World.put({:pruned, d["name"]}, true)
      {:ok, %{"removed" => true}}
    end
  end

  defmodule SpawnFx do
    @moduledoc false
    alias Polianka.Records.Kit.RequestsKitTest.World
    def live?(d), do: World.fact({:live, d["session"]}) == true
    def attached?(_d), do: true

    def start(d) do
      World.log({:start, d["session"]})
      World.put({:live, d["session"]}, true)
      {:ok, %{"started" => true}}
    end
  end

  defmodule HandoffFx do
    @moduledoc false
    alias Polianka.Records.Kit.RequestsKitTest.World
    def busy?(_d), do: false

    def handoff(d) do
      World.log({:handoff, d["session"]})
      {:ok, %{"handed_off" => true}}
    end
  end

  defmodule AdhocFx do
    @moduledoc "Odd asks need Lili (a card, then her decision); even ones run on a grant. A run starts, then ends."
    alias Polianka.Records.Kit.RequestsKitTest.World
    def policy(r), do: if(rem(r.data["n"], 2) == 0, do: {:grant, "g1"}, else: :lili)

    def run(r, key) do
      World.log({:run, {r.id, key}})
      n = World.fact({:runs, key}) || 0
      World.put({:runs, key}, n + 1)
      if n == 0 and rem(r.data["n"], 3) == 0, do: {:started, %{"run" => key}}, else: {:ok, %{"ran" => key}}
    end

    def open_card(r) do
      World.log({:card, r.id})
      World.put({:card, r.id}, :open)
      :ok
    end

    def ask_manager(r), do: open_card(r)

    def close_card(r) do
      World.put({:card, r.id}, :closed)
      :ok
    end
  end

  defmodule RunFx do
    @moduledoc false
    alias Polianka.Records.Kit.RequestsKitTest.World
    def status(sid), do: World.fact({:run, sid}) || "unknown"

    def apply(sid, run, _cmd) do
      World.log({:apply, {sid, run}})
      World.put({:run, sid}, run)
      {:ok, %{}}
    end

    def stop(sid, _why) do
      World.log({:stop, sid})
      World.put({:run, sid}, "stopped")
      {:ok, %{}}
    end
  end

  defp request_adapter(kind, mod, fx, write, check) do
    %{
      reconciler: mod,
      kinds: [kind],
      owner: Requests.owner("t1"),
      writer: "session:s1",
      setup: fn store ->
        World.reset()
        %{store: store, fx: fx}
      end,
      write: write,
      check: check,
      effects: fn _ctx -> World.log() end
    }
  end

  defp once(tag) do
    fn _ctx ->
      twice = for {x, n} <- World.dups(tag), n > 1, do: x
      assert twice == [], "#{tag} ran more than once for #{inspect(twice)}: #{inspect(World.log())}"
    end
  end

  defp request(ctx, kind, id), do: Store.get(ctx.store, kind, id, "request")

  defp land do
    request_adapter(
      "land",
      Land,
      LandFx,
      fn ctx, _slot, n ->
        {:ok, _} =
          Land.submit(ctx.store, "session:s1", "t1", "l#{n}", %{
            "name" => "w#{n}",
            "repo" => "r",
            "branch" => "b#{n}",
            "main" => "main"
          })

        {"land", "l#{n}"}
      end,
      fn ctx ->
        once(:merge).(ctx)
        once(:remove).(ctx)

        for {"land", id} <- ctx.keys, %{state: "done", data: d} <- [request(ctx, "land", id)] do
          assert LandFx.merged?(d) and LandFx.removed?(d), "#{id} done but not merged and removed"
        end
      end
    )
  end

  defp prune do
    request_adapter(
      "prune",
      Prune,
      PruneFx,
      fn ctx, _slot, n ->
        {:ok, r} = Prune.submit(ctx.store, "session:s1", "t1", "w#{n}", %{"path" => "/nowhere/w#{n}"})
        {"prune", r.id}
      end,
      once(:prune)
    )
  end

  defp spawn do
    "spawn"
    |> request_adapter(
      Spawn,
      SpawnFx,
      fn ctx, _slot, n ->
        {:ok, _} = Spawn.submit(ctx.store, "manager:m1", "t1", "s#{n}")
        {"spawn", "s#{n}"}
      end,
      once(:start)
    )
    |> Map.put(:writer, "manager:m1")
  end

  defp handoff do
    request_adapter(
      "handoff",
      Handoff,
      HandoffFx,
      fn ctx, _slot, n ->
        {:ok, r} = Handoff.submit(ctx.store, "session:s1", "t1", "s#{n}", %{"when" => "now"})
        {"handoff", r.id}
      end,
      once(:handoff)
    )
  end

  defp adhoc do
    request_adapter(
      "adhoc",
      Adhoc,
      AdhocFx,
      fn ctx, _slot, n ->
        {:ok, _} = Adhoc.submit(ctx.store, "session:s1", "t1", "x#{n}", %{"action" => "hub_action", "n" => n})
        if rem(n, 2) == 1, do: {:ok, _} = Adhoc.decide(ctx.store, "lili", "t1", "x#{n}", :accept)
        {"adhoc", "x#{n}"}
      end,
      fn ctx ->
        for {:run, {id, key}} <- World.log() do
          assert key == "adhoc:" <> id, "#{id} ran with effect key #{inspect(key)}"
          assert request(ctx, "adhoc", id).data["step"] in ~w(run started), "#{id} ran with no run step written"
        end

        for {"adhoc", id} <- ctx.keys, r = request(ctx, "adhoc", id), r.state in ~w(done failed cancelled) do
          refute World.fact({:card, id}) == :open, "#{id} is #{r.state} but its card is still open"
        end
      end
    )
    |> Map.put(:end, fn ctx, {kind, id} ->
      {:ok, _} = Requests.cancel(ctx.store, "session:s1", kind, id, "kit: cancelled mid-action", fx: AdhocFx)
    end)
  end

  defp session_run do
    %{
      reconciler: SessionRun,
      kinds: ["session_run"],
      owner: Requests.owner("t1"),
      setup: fn store ->
        World.reset()
        %{store: store, fx: RunFx}
      end,
      write: fn ctx, slot, n ->
        {:ok, _} =
          SessionRun.want(ctx.store, "lili", "t1", "s#{slot}", Enum.at(SessionRun.runs(), rem(n, 3)), %{
            "cmd_id" => "c#{n}"
          })

        {"session_run", "s#{slot}"}
      end,
      # level at rest: a live want is what the session does; an ended one left it stopped
      check: fn ctx ->
        for {"session_run", sid} <- Enum.uniq(ctx.keys) do
          w = Store.get(ctx.store, "session_run", sid, "wanted")
          want = if w.state == "ending", do: ["stopped", "unknown"], else: [w.data["run"]]
          assert RunFx.status(sid) in want, "#{sid} wants #{inspect(want)} but is #{RunFx.status(sid)}"
        end
      end,
      effects: fn _ctx -> World.facts() end
    }
  end

  property("land requests pass the reconciler kit", do: check_reconciler(land()))
  property("prune requests pass the reconciler kit", do: check_reconciler(prune()))
  property("spawn requests pass the reconciler kit", do: check_reconciler(spawn()))

  # Known gap: a crash or kill between `fx.handoff` and the `done` write hands off again on the next pass (no
  # world check first, no once-only key: `Handoff.World.handoff/1` sends the edge command again).
  @tag :known_gap
  property("handoff requests pass the reconciler kit", do: check_reconciler(handoff()))

  property "handoff requests pass the kit without a crash between the handoff and its write" do
    check_reconciler(
      Map.merge(handoff(), %{faults: ~w(crash_fetch crash_finish stale_fetch stale_item)a, kill_mid: false})
    )
  end

  property("adhoc requests pass the reconciler kit", do: check_reconciler(adhoc()))
  property("session_run wants pass the reconciler kit", do: check_reconciler(session_run()))
end
