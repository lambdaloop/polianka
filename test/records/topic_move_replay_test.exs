defmodule Polianka.Records.TopicMoveReplayTest do
  @moduledoc """
  Gate 2 for lane H: Quint traces of `fixtures/topic_move.qnt` replayed against the records store, with every
  node pass decided by `Polianka.TopicLink.HomeRec.decide/3` and written by `HomeRec.finish/3`, and every start
  checked through `HomeRec.may_start?/2`. After each step the stored pair, the start gate on both machines and the
  running sessions must equal the model state (which holds OneHome and GateHolds).
  """
  use ExUnit.Case, async: true

  alias Polianka.Records.{Store, Switch}
  alias Polianka.Test.QuintReplay
  alias Polianka.TopicLink.HomeRec

  @kind "topic_home"
  @topic "t1"
  @owner "node:t1"
  @traces Enum.map(1..3, &Path.expand("fixtures/topic_move_#{&1}.itf.json", __DIR__))

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    store = {:conn, db}
    {:ok, _} = Switch.set(store, "lili", @kind, @topic, "new")
    Process.put(:running, %{"a" => false, "b" => false})
    %{store: store}
  end

  def mapping do
    %{
      actions: %{
        "init" => &init/1,
        "pass" => &pass/1,
        "start" => &start/1,
        "crash" => &crash/1,
        "move" => &home/1,
        "cancel" => &home/1,
        "done" => fn _ -> [] end
      },
      project: &project/1,
      observe: &observe/1
    }
  end

  def init(_), do: [{"hub", {:want, @kind, @topic, %{topic: @topic, owner: @owner, data: %{"home" => "a"}}}}]

  # MoveRec's want (move) and cancel_move's want back: the next home and where it comes from
  def home(%{next: n}), do: [{"hub", {:want, @kind, @topic, %{data: %{"home" => n["home"], "from" => n["from"]}}}}]

  # one node reconciler pass on machine h: decide, act on the fake machine, write the result
  def pass(%{picks: %{"h" => h}, ctx: %{store: store}}) do
    pair = Store.pair(store, @kind, @topic)
    busy = Process.get(:running)[h]
    facts = %{daemons: if(busy, do: 1, else: 0), starting: 0, child: false}
    {action, result} = HomeRec.decide(pair, facts, h)
    if action == :stop, do: set_running(h, false)
    {:ok, _} = HomeRec.finish(pair, result, %{store: store, writer: @owner, key: @topic})
    []
  end

  def start(%{picks: %{"h" => h}, ctx: %{store: store}}) do
    # the model only starts through the gate; the store's gate must agree (checked again by observe)
    if HomeRec.may_start?(@topic, store: store, host: h), do: set_running(h, true)
    []
  end

  def crash(%{picks: %{"h" => h}}) do
    set_running(h, false)
    []
  end

  defp set_running(h, v), do: Process.put(:running, Map.put(Process.get(:running), h, v))

  def project(s) do
    seen = if s["seenV"] < 0, do: nil, else: {s["seenV"], s["seenSt"], s["seenHost"]}
    gate = fn h -> s["home"] == h and s["seenV"] == s["wantV"] and s["seenSt"] == "running" and s["seenHost"] == h end

    %{
      want_v: s["wantV"],
      home: s["home"],
      from: if(s["from"] == "", do: nil, else: s["from"]),
      seen: seen,
      stopping: if(s["seenSt"] == "pending", do: s["seenStop"]),
      running: s["running"],
      gate: %{"a" => gate.("a"), "b" => gate.("b")}
    }
  end

  def observe(%{store: store}) do
    %{wanted: w, seen: s} = Store.pair(store, @kind, @topic)
    data = w.data || %{}
    sd = (s && s.data) || %{}

    %{
      want_v: w.version,
      home: data["home"],
      from: data["from"],
      seen: s && {s.seen_version, s.state, sd["home"]},
      stopping: if(s && s.state == "pending", do: sd["stopping"]),
      running: Process.get(:running),
      gate: Map.new(["a", "b"], &{&1, HomeRec.may_start?(@topic, store: store, host: &1)})
    }
  end

  for {path, i} <- Enum.with_index(@traces, 1) do
    @path path
    test "quint move trace #{i} replays: one home, the gate follows the seen half", ctx do
      states = QuintReplay.load!(@path)
      actions = MapSet.new(states, & &1["mbt::actionTaken"])
      assert MapSet.subset?(MapSet.new(~w(move start pass)), actions)
      assert :ok = QuintReplay.run(states, mapping(), ctx)
    end
  end

  test "the traces cover stop, cancel and done" do
    states = Enum.flat_map(@traces, &QuintReplay.load!/1)
    assert Enum.any?(states, &(&1["seenSt"] == "pending"))
    assert Enum.any?(states, &(&1["mbt::actionTaken"] == "cancel"))
    assert Enum.any?(states, &(&1["mbt::actionTaken"] == "done"))
    refute Enum.any?(states, &(&1["running"]["a"] and &1["running"]["b"]))
  end

  test "a broken handoff (the new home starts before the old one released) fails the replay", ctx do
    # a hand-written trace where b claims the topic while a still runs it: the store's gate refuses it
    st = fn action, picks, want_v, home, from, seen, running ->
      {sv, sst, sh} = seen

      %{
        "mbt::actionTaken" => action,
        "mbt::nondetPicks" => picks,
        "wantV" => want_v,
        "home" => home,
        "from" => from,
        "seenV" => sv,
        "seenSt" => sst,
        "seenHost" => sh,
        "seenStop" => -1,
        "running" => running,
        "moving" => from != ""
      }
    end

    idle = %{"a" => false, "b" => false}
    a_runs = %{"a" => true, "b" => false}

    trace = [
      st.("init", %{}, 1, "a", "", {-1, "none", ""}, idle),
      st.("pass", %{"h" => "a"}, 1, "a", "", {1, "running", "a"}, idle),
      st.("start", %{"h" => "a"}, 1, "a", "", {1, "running", "a"}, a_runs),
      st.("move", %{}, 2, "b", "a", {1, "running", "a"}, a_runs),
      st.("pass", %{"h" => "b"}, 2, "b", "a", {2, "running", "b"}, a_runs)
    ]

    assert {:error, %{index: 4, action: "pass", reason: :mismatch}} = QuintReplay.run(trace, mapping(), ctx)
  end
end
