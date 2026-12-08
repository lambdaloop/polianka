defmodule Polianka.Records.Kit.TopicKitTest do
  # c13/c14: the topic home reconciler runs the shared kit on one machine ("a"). Each write sets the home of
  # t<slot> to "a" and opens or closes it; the fake machine starts the topic while starts are allowed.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.Store
  alias Polianka.TopicLink.{HomeRec, MetaRec}

  setup_all do
    Code.ensure_loaded!(HomeRec)
    Code.ensure_loaded!(MetaRec)
    :ok
  end

  defmodule World do
    @moduledoc "A fake machine per topic: allowed starts run one daemon, stop stops it, a block stops new starts."
    def facts(a, t), do: %{daemons: Agent.get(a, &get_in(&1, [t, :daemons])) || 0, starting: 0, child: false}
    def allow(a, t), do: Agent.update(a, &Map.put(&1, t, %{daemons: 1, allowed: true}))

    def block(a, t),
      do: Agent.update(a, &Map.update(&1, t, %{daemons: 0, allowed: false}, fn w -> %{w | allowed: false} end))

    def stop(a, t),
      do: Agent.update(a, &Map.update(&1, t, %{daemons: 0, allowed: false}, fn w -> %{w | daemons: 0} end))
  end

  defmodule Names do
    @moduledoc "A fake topic projection: names by topic, a count of renames."
    def name(a, t) do
      case Agent.get(a, &get_in(&1, [:names, t])) do
        nil -> {:error, :not_found}
        n -> {:ok, n}
      end
    end

    def rename(a, t, name) do
      Agent.get_and_update(a, fn st ->
        if Map.has_key?(st.names, t),
          do: {{:ok, %{"name" => name}}, %{st | names: Map.put(st.names, t, name), renames: st.renames + 1}},
          else: {{:error, :not_found}, st}
      end)
    end

    def topics(a), do: {:ok, Enum.to_list(Agent.get(a, & &1.names))}
    def add(a, t), do: Agent.update(a, fn st -> %{st | names: Map.put_new(st.names, t, "orig-#{t}")} end)
  end

  # Known gap: an ending (or closed) home is answered from one read of the machine. A read that missed a daemon
  # (stale, or a start that passed the gate just before) writes seen "gone" while it runs, and a caught-up key is
  # never read again, so the daemon is never stopped.
  @tag :known_gap
  property("topic homes pass the reconciler kit", do: check_reconciler(home()))

  property "topic homes pass the kit without stale reads" do
    check_reconciler(Map.put(home(), :faults, ~w(crash_fetch crash_act crash_finish stale_item)a))
  end

  property("topic names pass the reconciler kit", do: check_reconciler(meta()))

  # c13/c14: each write renames t<slot> to a name no other write uses; the hub applies it to the fake projection
  defp meta do
    %{
      reconciler: MetaRec,
      kinds: ["topic_meta"],
      owner: "hub",
      setup: fn store ->
        {:ok, a} = Agent.start(fn -> %{names: %{}, renames: 0} end)
        Process.put(:kit_names, a)
        %{store: store, world: {Names, a}}
      end,
      teardown: fn _ -> Agent.stop(Process.get(:kit_names)) end,
      write: fn ctx, slot, n ->
        t = "t#{slot}"
        Names.add(Process.get(:kit_names), t)
        {:ok, _} = MetaRec.rename(ctx.store, "lili", t, "name-#{t}-#{n}")
        {"topic_meta", t}
      end,
      check: fn ctx ->
        names = Agent.get(Process.get(:kit_names), & &1.names)

        for {"topic_meta", t} <- ctx.keys, w = Store.get(ctx.store, "topic_meta", t, "wanted") do
          s = Store.get(ctx.store, "topic_meta", t, "seen")

          if w.state == "ending",
            do: assert(s.state == "gone", "#{t} ended: seen #{s.state}"),
            else: assert({s.state, names[t]} == {"ok", w.data["name"]}, "#{t}: seen #{s.state}, named #{names[t]}")
        end
      end,
      effects: fn _ctx -> Agent.get(Process.get(:kit_names), & &1) end
    }
  end

  defp home do
    %{
      reconciler: HomeRec,
      kinds: ["topic_home"],
      owner: "node:t1",
      setup: fn store ->
        {:ok, a} = Agent.start(fn -> %{} end)
        Process.put(:kit_world, a)
        %{host: "a", world: {World, a}, store: store}
      end,
      teardown: fn _ -> Agent.stop(Process.get(:kit_world)) end,
      write: fn ctx, slot, n ->
        t = "t#{slot}"
        data = %{"home" => "a", "open" => rem(n, 3) != 2, "n" => n}
        {:ok, _} = Store.want(ctx.store, "lili", "topic_home", t, topic: t, owner: "node:t1", data: data)
        {"topic_home", t}
      end,
      check: fn ctx ->
        world = Agent.get(Process.get(:kit_world), & &1)

        for {"topic_home", t} <- ctx.keys, w = Store.get(ctx.store, "topic_home", t, "wanted") do
          s = Store.get(ctx.store, "topic_home", t, "seen")
          runs = get_in(world, [t, :daemons]) || 0

          case {w.state, w.data["open"]} do
            {"ending", _} -> assert {s.state, runs} == {"gone", 0}, "#{t} ended: seen #{s.state}, #{runs} running"
            {_, false} -> assert {s.state, runs} == {"closed", 0}, "#{t} closed: seen #{s.state}, #{runs} running"
            _ -> assert {s.state, runs} == {"running", 1}, "#{t} open: seen #{s.state}, #{runs} running"
          end

          assert HomeRec.may_start?(t, store: ctx.store, host: "a") == (w.state != "ending" and w.data["open"])
        end
      end,
      effects: fn _ctx -> Agent.get(Process.get(:kit_world), & &1) end
    }
  end
end
