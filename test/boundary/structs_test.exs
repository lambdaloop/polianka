defmodule Polianka.BoundaryStructsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Polianka.Boundary.{Event, Events, Parse, Report, ToolCall}
  alias Polianka.Counters

  # map_of/2 gives up when a small key space repeats; a list of pairs does not
  defp map_gen(key, val),
    do: StreamData.map(StreamData.list_of(StreamData.tuple({key, val}), max_length: 6), &Map.new/1)

  defp term_gen do
    scalar =
      StreamData.one_of([
        StreamData.constant(nil),
        StreamData.integer(),
        StreamData.string(:printable),
        StreamData.boolean()
      ])

    key =
      StreamData.one_of([
        StreamData.string(:alphanumeric),
        StreamData.atom(:alphanumeric),
        StreamData.member_of(~w(type payload v node session blocks to text))
      ])

    StreamData.one_of([
      scalar,
      map_gen(key, StreamData.one_of([scalar, StreamData.list_of(scalar), map_gen(key, scalar)]))
    ])
  end

  describe "Event.parse" do
    test "input.received becomes a struct, unknown keys go to extra" do
      raw = %{
        "type" => "input.received",
        "v" => 2,
        "seq" => 7,
        "payload" => %{"node" => "s1", "actor" => "human", "zzz" => 1}
      }

      assert {:ok,
              %Event{
                type: "input.received",
                v: 2,
                extra: %{"seq" => 7},
                payload: %Events.InputReceived{node: "s1", actor: "human", extra: %{"zzz" => 1}}
              }} = Event.parse(raw)
    end

    test "a missing required key is an error naming it, and is counted" do
      Counters.reset()
      assert {:error, {:missing, "node"}} = Event.parse(%{"type" => "input.delivered", "payload" => %{"cmd_id" => "c"}})
      assert Counters.count("event:node") >= 1
    end

    test "a queued input.delivered keeps the busy reason jcode gave, as its own field" do
      assert {:ok, %Event{payload: %Events.InputDelivered{how: "queued", reason: "turn running", extra: extra}}} =
               Event.parse(%{
                 "type" => "input.delivered",
                 "payload" => %{"node" => "s1", "cmd_id" => "c", "how" => "queued", "reason" => "turn running"}
               })

      refute Map.has_key?(extra, "reason")
    end

    test "session.status needs no key, command.* and unknown types parse" do
      assert {:ok, %Event{payload: %Events.SessionStatus{status: "working"}}} =
               Event.parse(%{"type" => "session.status", "payload" => %{"status" => "working"}})

      assert {:ok, %Event{payload: %Events.Command{cmd_id: "c1"}}} =
               Event.parse(%{"type" => "command.expired", "payload" => %{"cmd_id" => "c1"}})

      assert {:ok, %Event{payload: %{"a" => 1}}} = Event.parse(%{"type" => "x.y", "payload" => %{"a" => 1}})
    end

    test "atom keys, JSON text payloads and unversioned events" do
      assert {:ok, %Event{v: nil, payload: %Events.InputReceived{node: "n"}}} =
               Event.parse(%{type: "input.received", payload: ~s({"node":"n"})})
    end

    test "upcast brings a v1 payload to the current one" do
      assert %{"tools_used" => ["a", "b"]} = Event.upcast("turn.ended", 1, %{"tools_used" => %{"b" => 1, "a" => 1}})
    end

    property "never raises" do
      check all(t <- term_gen(), max_runs: 300) do
        assert match?({:ok, _}, Event.parse(t)) or match?({:error, _}, Event.parse(t))
      end
    end

    property "typed payloads: parse never raises for random payloads" do
      check all(
              p <- term_gen(),
              type <- StreamData.member_of(["input.received", "input.delivered", "session.status", "command.expired"]),
              max_runs: 300
            ) do
        assert match?({:ok, _}, Event.parse(%{"type" => type, "payload" => p})) or
                 match?({:error, _}, Event.parse(%{"type" => type, "payload" => p}))
      end
    end
  end

  describe "ToolCall.parse" do
    test "hub_send args struct round-trips to the map" do
      args = %{"to" => "s", "text" => "hi", "extra_key" => 1}
      assert {:ok, %ToolCall.HubSend{to: "s", extra: %{"extra_key" => 1}} = s} = ToolCall.parse("hub_send", args)
      assert ToolCall.to_map(s) == args
    end

    test "tools without a struct keep the map, non-maps are errors" do
      assert {:ok, %{"a" => 1}} = ToolCall.parse("other", %{a: 1})
      assert {:error, :not_a_map} = ToolCall.parse("hub_send", [1])
    end

    property "never raises; to_map of a parsed struct equals the stringified non-nil args" do
      check all(
              a <-
                map_gen(
                  StreamData.member_of(~w(to text as model result ops zz)),
                  StreamData.one_of([StreamData.integer(), StreamData.string(:printable)])
                ),
              tool <- StreamData.member_of(~w(hub_send contact_parent hub_status report_update other)),
              max_runs: 200
            ) do
        assert {:ok, s} = ToolCall.parse(tool, a)
        assert ToolCall.to_map(s) == a
      end
    end
  end

  describe "Report.parse" do
    test "a report doc" do
      doc = %{"session" => "s", "rev" => 3, "blocks" => [%{"id" => "now"}], "answer" => ["p_1"]}
      assert {:ok, %Report{session: "s", rev: 3, folded: [], extra: %{"answer" => ["p_1"]}} = r} = Report.parse(doc)
      assert Report.to_map(r)["blocks"] == [%{"id" => "now"}]
    end

    test "errors name the key" do
      assert {:error, {:missing, "session"}} = Report.parse(%{"rev" => 1})
      assert {:error, {:missing, "blocks"}} = Report.parse(%{"session" => "s", "blocks" => "x"})
      assert {:error, :not_a_map} = Report.parse(nil)
    end

    property "never raises" do
      check all(t <- term_gen(), max_runs: 300) do
        assert match?({:ok, _}, Report.parse(t)) or match?({:error, _}, Report.parse(t))
      end
    end
  end

  describe "parse errors" do
    test "are counted per kind and key (shown on /status under counters)" do
      Counters.reset()
      Parse.error(:edge_frame, {:missing, "t"})
      Parse.error(:edge_frame, {:missing, "t"})
      assert Counters.report()["parse_error:edge_frame:t"]["count"] == 2
    end

    test "a batch keeps only events the struct parser accepts" do
      good = %{"type" => "input.received", "payload" => %{"node" => "n"}}
      bad = %{"type" => "input.received", "payload" => %{}}
      assert [%Event{payload: %Events.InputReceived{node: "n"}}] = Event.parse_events([good, bad])
      assert Counters.report()["parse_error:event:node"]["count"] >= 1
    end
  end
end
