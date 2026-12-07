defmodule Polianka.Records.MonitorsReplayTest do
  @moduledoc """
  Gate 3 for lane I: the quint-generated toy trace replays with every record monitor zero after each step
  (the projection says "no violations" and the observation is `Monitors.violations/2` of the store), and a
  trace step that breaks a monitor names the step.
  """
  use ExUnit.Case, async: true

  alias Polianka.Records.Monitors
  alias Polianka.Test.QuintReplay, as: R

  @fixture Path.expand("fixtures/toy_records.itf.json", __DIR__)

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
    do: [
      {"hub",
       {:request, "wake", "k1", %{topic: "t1", owner: "session:a", parent: "watch:w1", data: %{"effect_key" => "w1:1"}}}}
    ]

  def start(_), do: [{"session:a", {:advance, "wake", "k1", "running", %{}}}]
  def complete(_), do: [{"session:a", {:advance, "wake", "k1", "done", %{reason: "woke"}}}]
  def close(_), do: [{"lili", {:end, "watch", "w1", "stop"}}]

  def project(_s), do: %{monitors: []}
  def read(%{store: s}), do: %{monitors: s |> Monitors.violations(%{now: 0}) |> Enum.map(& &1.prop)}

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    %{store: {:conn, db}}
  end

  test "the toy fixture replays with every record monitor zero after each step", ctx do
    assert :ok = R.run(@fixture, @toy, ctx)
    assert :ok = Monitors.assert_zero(ctx.store)
  end

  test "a second live wake with the same effect key breaks OnceEach at that step", ctx do
    st = fn a, v -> %{"mbt::actionTaken" => a, "wantV" => v, "seenV" => -1, "ending" => false, "req" => "new"} end

    dup = fn _ ->
      [{"hub", {:request, "wake", "k2", %{topic: "t1", owner: "session:a", data: %{"effect_key" => "w1:1"}}}}]
    end

    toy = put_in(@toy, [:actions, "send_again"], dup)
    trace = [st.("init", 0), st.("decide", 1), st.("send", 1), st.("send_again", 1)]

    assert {:error, %{index: 3, action: "send_again", reason: :mismatch, actual: %{monitors: props}}} =
             R.run(trace, toy, ctx)

    assert "OnceEach" in props and "EffectKeyOnce" in props
  end
end
