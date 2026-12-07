defmodule Polianka.Records.QuintReplayTest do
  use ExUnit.Case, async: true

  alias Polianka.Test.QuintReplay, as: R

  @fixture Path.expand("fixtures/toy_records.itf.json", __DIR__)

  # Mapping for test/records/fixtures/toy_records.qnt: one wanted "watch" record and one "wake" request under it.
  @toy %{
    actions: %{
      "decide" => &__MODULE__.decide/1,
      "observe" => &__MODULE__.observe/1,
      "send" => &__MODULE__.send/1,
      "start" => &__MODULE__.start/1,
      "complete" => &__MODULE__.complete/1,
      "close" => &__MODULE__.close/1
    },
    project: &__MODULE__.project/1,
    observe: &__MODULE__.read/1
  }

  def decide(%{prev: %{"wantV" => 0}}), do: [{"lili", {:want, "watch", "w1", %{topic: "t1", owner: "node:t1"}}}]
  def decide(_), do: [{"lili", {:want, "watch", "w1", %{}}}]

  def observe(%{next: %{"seenV" => v}}),
    do: [{"node:t1", {:see, "watch", "w1", %{seen_version: v, reason: "applied"}}}]

  def send(_),
    do: [{"hub", {:request, "wake", "k1", %{topic: "t1", owner: "session:a", parent: "watch:w1"}}}]

  def start(_), do: [{"session:a", {:advance, "wake", "k1", "running", %{}}}]
  def complete(_), do: [{"session:a", {:advance, "wake", "k1", "done", %{reason: "woke"}}}]
  def close(_), do: [{"lili", {:end, "watch", "w1", "stop"}}]

  def project(s) do
    %{
      want_v: s["wantV"],
      seen_v: if(s["seenV"] < 0, do: nil, else: s["seenV"]),
      ending: s["ending"],
      req: if(s["req"] == "none", do: nil, else: s["req"])
    }
  end

  def read(%{store: s}) do
    %{
      want_v: R.wanted_version(s, "watch", "w1"),
      seen_v: R.seen_version(s, "watch", "w1"),
      ending: R.ending?(s, "watch", "w1"),
      req: R.request_state(s, "wake", "k1")
    }
  end

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    %{store: {:conn, db}}
  end

  defp st(action, want, seen, ending, req),
    do: %{"mbt::actionTaken" => action, "wantV" => want, "seenV" => seen, "ending" => ending, "req" => req}

  test "the quint-generated fixture trace replays against the store", ctx do
    states = R.load!(@fixture)
    assert length(states) == 11
    assert hd(states)["wantV"] == 0
    assert :ok = R.run(@fixture, @toy, ctx)
  end

  test "ending cancels the open request and a later send is cancelled at once", ctx do
    trace = [
      st("init", 0, -1, false, "none"),
      st("decide", 1, -1, false, "none"),
      st("send", 1, -1, false, "new"),
      st("start", 1, -1, false, "running"),
      st("close", 2, -1, true, "cancelled"),
      st("observe", 2, 2, true, "cancelled")
    ]

    assert :ok = R.run(trace, @toy, ctx)
  end

  test "send after close yields a cancelled request", ctx do
    trace = [st("init", 0, -1, false, "none"), st("decide", 1, -1, false, "none"), st("close", 2, -1, true, "none")]
    assert :ok = R.run(trace ++ [st("send", 2, -1, true, "cancelled")], @toy, ctx)
  end

  test "a model/store disagreement names the step", ctx do
    trace = [st("init", 0, -1, false, "none"), st("decide", 1, -1, false, "none"), st("send", 1, -1, false, "done")]

    assert {:error, %{index: 2, action: "send", reason: :mismatch, expected: %{req: "done"}, actual: %{req: "new"}}} =
             R.run(trace, @toy, ctx)
  end

  test "a refused op and an unmapped action fail the replay", ctx do
    # The model lets the owner see version 1 before any want exists: the store must refuse.
    bad = [st("init", 0, -1, false, "none"), st("observe", 0, 1, false, "none")]
    assert {:error, %{index: 1, reason: :store_refused}} = R.run(bad, @toy, ctx)

    unmapped = [st("init", 0, -1, false, "none"), st("teleport", 0, -1, false, "none")]
    assert {:error, %{index: 1, reason: :unmapped_action}} = R.run(unmapped, @toy, ctx)
    assert :ok = R.run(unmapped, Map.put(@toy, :unknown, :skip), ctx)
  end

  test ":expect_error passes only when the store refuses", ctx do
    # A model step that tries to see version 1 of a record nobody wants and leaves the state unchanged.
    early_see = [{"node:t1", {:see, "watch", "w1", %{seen_version: 1, reason: "x"}}}]
    trace = [st("init", 0, -1, false, "none"), st("peek", 0, -1, false, "none")]

    refusing = put_in(@toy, [:actions, "peek"], fn _ -> {:expect_error, early_see} end)
    assert :ok = R.run(trace, refusing, ctx)

    decide = [{"lili", {:want, "watch", "w1", %{topic: "t1", owner: "node:t1"}}}]
    accepting = put_in(@toy, [:actions, "peek"], fn _ -> {:expect_error, decide} end)
    assert {:error, %{index: 1, reason: :store_accepted}} = R.run(trace, accepting, ctx)
  end

  test "decode handles ITF value forms" do
    assert R.decode(%{"#bigint" => "-12"}) == -12
    assert R.decode(%{"#set" => [%{"#bigint" => "1"}, %{"#bigint" => "1"}]}) == MapSet.new([1])
    assert R.decode(%{"#tup" => ["a", %{"#bigint" => "2"}]}) == {"a", 2}
    assert R.decode(%{"#map" => [["k", %{"#bigint" => "3"}]]}) == %{"k" => 3}
    assert R.decode(%{"tag" => "Some", "value" => %{"#bigint" => "4"}}) == 4
    assert R.decode(%{"tag" => "None", "value" => %{"#tup" => []}}) == nil
    assert R.decode(%{"tag" => "Ask", "value" => "x"}) == %{"tag" => "Ask", "value" => "x"}
  end
end
