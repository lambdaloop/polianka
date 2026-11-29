defmodule PoliankaWeb.VisitsBackfillTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.Attention.Activity
  alias PoliankaWeb.Visits
  alias PoliankaWeb.Visits.Backfill

  # 2019-06-01 12:00 UTC: a day no other test writes to
  @base 1_559_390_400

  test "touches of one moment from two sources fold into one visit" do
    assert Backfill.fold([], [{1000, "a"}, {1000, "a"}, {1010, "a"}], 2000, 3000) == [[1000, 40, "a"]]
  end

  test "a gap over 60 s splits touches into two visits" do
    assert Backfill.fold([], [{1000, "a"}, {1100, "a"}], 2000, 3000) == [[1000, 30, "a"], [1100, 30, "a"]]
  end

  test "journal pings replace touches from their start on, and touches before it stay" do
    pings = [{2000, "a", true}, {2030, "a", false}]
    touches = [{1000, "b"}, {2005, "c"}]
    assert Backfill.fold(pings, touches, 2000, 3000) == [[1000, 30, "b"], [2000, 30, "a"]]
  end

  test "nothing at or after the cut-off is written" do
    assert Backfill.fold([], [{5000, "a"}], 0, 4000) == []
  end

  test "only Lili's own actions count as touches" do
    assert Backfill.touch("input.received", "s1", %{"actor" => "human"}) == "s1"
    assert Backfill.touch("input.received", "s1", %{"actor" => "agent"}) == nil
    assert Backfill.touch("ask.answered", "s1", %{"answer" => %{"actor" => "human"}}) == "s1"
    assert Backfill.touch("ask.answered", "s1", %{"answer" => %{"actor" => "agent"}}) == nil
    assert Backfill.touch("user", "s1", %{"actor" => "human", "sid" => "s2"}) == "s2"
    assert Backfill.touch("command.created", nil, %{"actor" => "human"}) == nil
  end

  defp store_rows do
    [
      ["input.received", "s1", "2020-03-04T10:00:00Z", "t1", ~s({"actor":"human"})],
      ["input.received", "s1", "2020-03-04T10:00:05Z", "t1", ~s({"actor":"agent"})],
      ["topic.hello", nil, "2020-03-04T10:00:01Z", "t1", ~s({"topic":{"name":"jcode"}})],
      [
        "session.spawned",
        "s1",
        "2020-03-04T10:00:02Z",
        "t1",
        ~s({"actor":"human","session":{"id":"s1","name":"Build","depth":1}})
      ]
    ]
  end

  test "store rows give one touch per human action, and session names from spawn events" do
    assert Backfill.store_touches(store_rows()) == [{1_583_316_000, "s1"}, {1_583_316_002, "s1"}]
    assert Backfill.store_names(store_rows()) == %{"s1" => ["jcode", "Build", false]}
  end

  test "old hub transcript rows skip delegated task prompts" do
    rows = [
      ["s1", "2020-03-04T10:00:00Z", ~s({"text":"hello there"})],
      ["s1", "2020-03-04T10:01:00Z", ~s({"text":"Begin your task: build it"})],
      ["s2", "2020-03-04T10:02:00Z", ~s({"text":"ok"})]
    ]

    assert Backfill.hub_touches(rows) == {[{1_583_316_000, "s1"}, {1_583_316_120, "s2"}], 1}
  end

  test "old hub sessions name their topic, and depth 0 is the manager" do
    rows = [["s1", "Build", nil, 0, "jcode"], ["s2", nil, "Title", 1, nil]]

    assert Backfill.hub_names(rows) == %{"s1" => ["jcode", "Build", true], "s2" => ["", "Title", false]}
  end

  test "pi sessions of a polianka topic give touches and names; other pi sessions are skipped" do
    dir = Path.join(System.tmp_dir!(), "pi-bf-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "--x--"))
    on_exit(fn -> File.rm_rf!(dir) end)

    polianka = [
      ~s({"type":"session","id":"pi-1","timestamp":"2020-03-04T09:00:00Z","cwd":"/x"}),
      ~s({"type":"custom","customType":"polianka.topic","data":{"name":"jcode"}}),
      ~s({"type":"message","timestamp":"2020-03-04T10:00:00Z","message":{"role":"user","content":[{"type":"text","text":"fix the chart"}]}}),
      ~s({"type":"message","timestamp":"2020-03-04T10:05:00Z","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}})
    ]

    other = [
      ~s({"type":"session","id":"pi-2"}),
      ~s({"type":"message","timestamp":"2020-03-04T10:00:00Z","message":{"role":"user","content":"hi"}})
    ]

    File.write!(Path.join([dir, "--x--", "a.jsonl"]), Enum.join(polianka, "\n"))
    File.write!(Path.join([dir, "--x--", "b.jsonl"]), Enum.join(other, "\n"))

    assert {[{1_583_316_000, "pi-1"}], %{"pi-1" => ["jcode", "fix the chart", false]}} = Backfill.pi_sources([dir])
  end

  test "a second run leaves the same visits, and a stored name reaches the activity page" do
    nid = "bf_#{System.unique_integer([:positive])}"
    touches = [{@base, nid}, {@base + 10, nid}, {@base + 200, nid}]
    names = %{nid => ["jcode", "Named", false]}
    opts = [lines: [], before: @base + 100_000, touches: touches, names: names]

    assert {:ok, %{visits: 2, days: 1, sessions: 1, names: 1, seconds: 70}} = Backfill.run(opts)
    mine = mine(nid)
    assert mine == [[@base, 40, nid], [@base + 200, 30, nid]]

    assert {:ok, %{visits: 2}} = Backfill.run(opts)
    assert mine(nid) == mine

    assert [["jcode", "Named", false]] = Activity.payload([], mine, @base, names).s
  end

  defp mine(nid), do: Enum.filter(Visits.all(from: @base - 1, to: @base + 1000), fn [_, _, n] -> n == nid end)

  test "B210: a store that cannot answer the remembered cut-off is an error, not a new cut-off" do
    old = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(old || [], :store_name, :no_such_store_b210))

    on_exit(fn ->
      if old,
        do: Application.put_env(:polianka, Polianka.Topic, old),
        else: Application.delete_env(:polianka, Polianka.Topic)
    end)

    assert Backfill.run(lines: [], touches: [], names: %{}) == {:error, :cutoff_unreadable}
  end
end
