defmodule Polianka.Records.Kit.MoveKitTest do
  # c13/c14: the hub's topic_move reconciler runs the shared kit. Two plain topic_home runners (machines "a" and
  # "b") hand the topic over; the kit's faults hit only the hub runner. Each write moves t<slot> to the machine
  # its wanted home does not name; an end cancels the move (a started move cannot be cancelled).
  use ExUnit.Case, async: false
  use ExUnitProperties

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.{ReconcilerKit, Store}
  alias Polianka.TopicLink.{HomeRec, MoveRec}

  @moduletag :capture_log
  @hosts ~w(a b)

  setup_all do
    Enum.each([HomeRec, MoveRec], &Code.ensure_loaded!/1)
    :ok
  end

  defmodule World do
    @moduledoc "A fake machine: daemons per topic; allow starts one, stop stops them."
    def facts(a, t), do: %{daemons: Agent.get(a, &Map.get(&1, t, 0)), starting: 0, child: false}
    def allow(a, t), do: Agent.update(a, &Map.put(&1, t, 1))
    def block(_a, _t), do: :ok
    def stop(a, t), do: Agent.update(a, &Map.put(&1, t, 0))
  end

  @tag timeout: 600_000
  property("topic moves pass the reconciler kit", do: check_reconciler(adapter()))

  defp worlds, do: Process.get(:kit_worlds)

  defp adapter do
    %{
      reconciler: MoveRec,
      kinds: ["topic_move"],
      owner: "hub",
      writer: "lili",
      runner_opts: [sweep_ms: 100],
      setup: &start_homes/1,
      teardown: fn _ ->
        Enum.each(Process.get(:kit_home_ids), &ExUnit.Callbacks.stop_supervised/1)
        Enum.each(worlds(), fn {_, a} -> Agent.stop(a) end)
      end,
      write: fn ctx, slot, _n ->
        t = "t#{slot}"

        if Store.get(ctx.store, "topic_home", t, "wanted") == nil,
          do:
            {:ok, _} =
              Store.want(ctx.store, "lili", "topic_home", t, topic: t, owner: "node:t1", data: %{"home" => "a"})

        to = if Store.get(ctx.store, "topic_home", t, "wanted").data["home"] == "a", do: "b", else: "a"
        {:ok, r} = MoveRec.request_move(ctx.store, "lili", t, to)
        {"topic_move", r.id}
      end,
      end: fn ctx, {"topic_move", id} ->
        case MoveRec.cancel_move(ctx.store, "lili", id) do
          {:ok, _} -> :ok
          {:error, :already_started} -> :ok
          {:error, {:final, _}} -> :ok
        end
      end,
      check: &holds/1,
      effects: fn _ctx -> Map.new(worlds(), fn {h, a} -> {h, Agent.get(a, & &1)} end) end
    }
  end

  defp start_homes(store) do
    worlds = Map.new(@hosts, fn h -> {h, elem(Agent.start(fn -> %{} end), 1)} end)
    Process.put(:kit_worlds, worlds)

    ids =
      for h <- @hosts do
        id = {:kit_home, h, make_ref()}

        ReconcilerKit.start_runner(store,
          id: id,
          reconciler: HomeRec,
          owner: "node:t1",
          kinds: ["topic_home"],
          state: %{host: h, world: {World, worlds[h]}, store: store},
          sweep_ms: 50,
          sweep_on_start: true,
          reader: "node:t1/#{h}"
        )

        id
      end

    Process.put(:kit_home_ids, ids)
    %{store: store, core: "core"}
  end

  defp holds(ctx) do
    topics =
      for {"topic_move", id} <- ctx.keys, uniq: true, do: Store.get(ctx.store, "topic_move", id, "request").topic

    for t <- topics do
      # the homes settle after the move: a done move drops "from", a cancel writes the home back
      Polianka.TestWait.until(fn -> home_settled?(ctx.store, t) end, 10_000, 20)
      w = Store.get(ctx.store, "topic_home", t, "wanted")
      home = w.data["home"]
      s = Store.get(ctx.store, "topic_home", t, "seen")
      assert {s.seen_version, s.state, s.data["home"]} == {w.version, "running", home}, "#{t}: #{inspect(s)}"
      runs = Map.new(worlds(), fn {h, a} -> {h, Agent.get(a, &Map.get(&1, t, 0))} end)
      assert runs == Map.new(@hosts, &{&1, if(&1 == home, do: 1, else: 0)}), "#{t} on #{home}: #{inspect(runs)}"
      assert Enum.filter(@hosts, &HomeRec.may_start?(t, store: ctx.store, host: &1)) == [home]
    end
  end

  defp home_settled?(store, t) do
    %{wanted: w, seen: s} = Store.pair(store, "topic_home", t)
    s != nil and s.seen_version == w.version and s.state == "running" and s.data["home"] == w.data["home"]
  end
end
