defmodule JcodeProtocol.FixturesTest do
  use ExUnit.Case, async: true

  alias JcodeProtocol.{Frame, Schema, TestFixtures}

  @extras Schema.extra_fixtures()

  describe "every fixture" do
    for name <- TestFixtures.names() do
      @name name

      test "#{name} validates against the schema" do
        map = TestFixtures.json!(@name)
        assert :ok == Schema.validate_frame(map)

        if @name not in @extras do
          {type, kind, variant} = TestFixtures.parse_name(@name)
          assert type in Schema.types()
          assert kind == map["kind"]
          if map["type"], do: assert(map["type"] == type)
          assert :ok == Schema.validate_body(type, kind, map["body"])
          assert :ok == Schema.validate_message(map, type)
          if variant, do: assert(map["body"]["role"] == variant)
        end
      end

      test "#{name} round-trips through Frame unchanged" do
        raw = TestFixtures.read!(@name)
        map = JSON.decode!(raw)
        assert {:ok, frame} = Frame.decode(raw)
        assert Frame.to_map(frame) == map
        assert {:ok, line} = Frame.encode(frame)
        assert String.ends_with?(line, "\n")
        refute line |> String.trim_trailing("\n") |> String.contains?("\n")
        assert {:ok, ^frame} = Frame.decode(line)
        assert JSON.decode!(line) == map
      end
    end
  end

  describe "coverage" do
    test "x-messages and the fixture files agree exactly" do
      expected =
        for type <- Schema.types(),
            kind <- Schema.kinds(type),
            name <- names(type, kind, Schema.variants(type)),
            into: MapSet.new(@extras),
            do: name

      actual = MapSet.new(TestFixtures.names())

      missing = MapSet.difference(expected, actual) |> Enum.sort()
      orphans = MapSet.difference(actual, expected) |> Enum.sort()
      assert missing == [], "x-messages entries without a fixture: #{inspect(missing)}"
      assert orphans == [], "fixtures without an x-messages entry: #{inspect(orphans)}"
    end

    test "error.res.json is an extra fixture and an error response" do
      assert "error.res.json" in @extras
      assert %{"kind" => "res", "ok" => false, "error" => %{"code" => _}} = TestFixtures.json!("error.res.json")
    end

    test "every message has a body ref for each of its kinds, and a kind" do
      for type <- Schema.types() do
        kinds = Schema.kinds(type)
        assert kinds in [~w(req res), ~w(ev)], "#{type} has kinds #{inspect(kinds)}"
        for kind <- kinds, do: assert(%{"$ref" => _} = %{"$ref" => Schema.messages()[type][kind]})
      end
    end

    test "the message list matches protocol.md" do
      assert Schema.types() ==
               Enum.sort(~w(
                 hello session.open session.close session.update session.stop server.shutdown
                 task.start task.status task.output task.wait task.cancel task.list task.progress
                 schedule.create schedule.cancel schedule.list
                 deliver reload.begin reload.cancel ping
                 jcode.stop work.list jcode.state session.opened session.closed records.hint
               ))
    end

    test "the schema's frame cap and version match the library" do
      assert Schema.max_frame_bytes() == JcodeProtocol.max_frame_bytes()
      assert Schema.schema()["x-version"] == JcodeProtocol.version()
    end
  end

  defp names(type, kind, []), do: ["#{type}.#{kind}.json"]
  defp names(type, kind, variants), do: for(v <- variants, do: "#{type}.#{kind}.#{v}.json")
end
