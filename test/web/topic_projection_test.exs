defmodule PoliankaWeb.TopicProjectionTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.Read.{Fields, Timeline}

  @fields ~w(id name title archived_at completed_at parent outcome)

  @sessions [
    %{"id" => "m", "name" => "manager", "topic" => "t1", "sandbox" => "secret", "prompt" => String.duplicate("p", 500)},
    %{
      "id" => "c1",
      "name" => "worker",
      "topic" => "t1",
      "parent" => "m",
      "completed_at" => "2026-12-08T10:00:00Z",
      "outcome" => "shipped",
      "prompt" => String.duplicate("p", 500),
      "access" => %{"x" => 1}
    },
    %{
      "id" => "c2",
      "name" => "old",
      "topic" => "t1",
      "parent" => "m",
      "completed_at" => "2026-12-08T11:00:00Z",
      "archived_at" => "2026-12-08T12:00:00Z"
    }
  ]

  # a node that honours `fields:` (new) or ignores the options (an older node): both answer the same way for cards
  defp reader(projects?) do
    fn
      :table, [_tid, "sessions"] -> {:ok, @sessions}
      :table, [_tid, "sessions", opts] -> {:ok, if(projects?, do: Fields.take(@sessions, opts), else: @sessions)}
      :reported, _ -> {:ok, []}
      :table, _ -> {:ok, []}
    end
  end

  # the card fields that matter: a projected session row keeps the same keys the cards read
  defp normalize(cards) do
    Enum.map(cards, &Map.update(&1, :row, nil, fn row -> if is_map(row), do: Map.take(row, @fields), else: row end))
  end

  test "fields keep only the listed keys, and rows stay whole without fields" do
    rows = [%{"id" => "a", "prompt" => "x", "name" => "n"}]

    assert Fields.take(rows, fields: ["id", "name"]) == [%{"id" => "a", "name" => "n"}]
    assert Fields.take(rows, []) == rows
    assert Fields.take(rows, slim: true) == rows
  end

  test "manager page cards are the same with projected and full session rows, and a done card keeps its outcome" do
    full = Timeline.cards("m", "t1", true, reader(false))
    projected = Timeline.cards("m", "t1", true, reader(true))

    assert normalize(projected) == normalize(full)

    done = Enum.filter(projected, &(&1._card == :done))
    assert Enum.map(done, & &1.entry_id) == ["card-done-c1"]
    [card] = done
    assert card.from == "worker"
    assert card.row["outcome"] == "shipped"
    refute Map.has_key?(card.row, "prompt")
    refute Map.has_key?(card.row, "access")
  end

  test "a session page's cards are the same with projected and full session rows" do
    assert normalize(Timeline.cards("m", "t1", false, reader(true))) ==
             normalize(Timeline.cards("m", "t1", false, reader(false)))
  end

  describe "where slices" do
    @rows [
      %{"id" => "a", "node" => "n1", "post" => "p1"},
      %{"id" => "b", "node" => "n2", "post" => "p2"},
      %{"id" => "c", "node" => 7, "post" => "p3"},
      %{"id" => "d", "post" => "p1"}
    ]

    test "an equal value keeps the rows with it, a list keeps any of them, a missing key keeps none" do
      assert Enum.map(Fields.take(@rows, where: [{"node", "n1"}]), & &1["id"]) == ["a"]
      assert Enum.map(Fields.take(@rows, where: [{"post", ["p1", "p3"]}]), & &1["id"]) == ["a", "c", "d"]
      assert Fields.take(@rows, where: [{"nope", "x"}]) == []
      assert Enum.map(Fields.take(@rows, where: [{"node", "7"}]), & &1["id"]) == ["c"]
    end

    test "where and fields work together" do
      assert Fields.take(@rows, where: [{"node", "n2"}], fields: ["id"]) == [%{"id" => "b"}]
    end

    test "the ETS guards select the same rows as take for string values" do
      tab = :ets.new(:fields_guard, [:ordered_set])
      Enum.each(@rows, &:ets.insert(tab, {{"posts", &1["id"]}, &1}))

      for where <- [[{"node", "n1"}], [{"post", ["p1", "p2"]}], [{"nope", "x"}]] do
        got = :ets.select(tab, [{{{"posts", :_}, :"$1"}, Fields.guards(where: where), [:"$1"]}])
        assert Enum.sort_by(got, & &1["id"]) == Fields.take(@rows, where: where)
      end

      assert Fields.guards([]) == []
      assert Fields.guards(where: [{"node", 7}]) == []
    end
  end

  # one session's own rows of posts, results, grants and attachments out of a topic that has two sessions' rows
  defp sliced_reader(slices?) do
    posts = [
      %{"id" => "p1", "node" => "c1", "text" => "hello", "created_at" => "2026-12-08T10:00:00Z"},
      %{"id" => "p2", "node" => "c2", "text" => "other", "created_at" => "2026-12-08T10:01:00Z"}
    ]

    results = [
      %{"id" => "r1", "post" => "p1", "node" => "c1", "status" => "done", "created_at" => "2026-12-08T10:05:00Z"},
      %{"id" => "r2", "post" => "p2", "node" => "c2", "status" => "done", "created_at" => "2026-12-08T10:06:00Z"}
    ]

    atts = [
      %{"id" => "a1", "post" => "p1", "name" => "x.txt", "idx" => 0},
      %{"id" => "a2", "post" => "p2", "name" => "y.txt", "idx" => 0}
    ]

    grants = [%{"id" => "g1", "session" => "c1"}, %{"id" => "g2", "session" => "c2"}]
    all = %{"posts" => posts, "results" => results, "attachments" => atts, "grants" => grants}

    fn
      :table, [_tid, "sessions"] -> {:ok, @sessions}
      :table, [_tid, "sessions", opts] -> {:ok, Fields.take(@sessions, opts)}
      :table, [_tid, t] -> {:ok, Map.get(all, t, [])}
      :table, [_tid, t, opts] -> {:ok, Map.get(all, t, []) |> maybe_take(slices?, opts)}
      :reported, _ -> {:ok, []}
      _, _ -> {:ok, []}
    end
  end

  defp maybe_take(rows, true, opts), do: Fields.take(rows, opts)
  defp maybe_take(rows, false, _opts), do: rows

  test "a session page's cards are the same whether the node slices the rows or sends them whole" do
    sliced = Timeline.cards("c1", "t1", false, sliced_reader(true))
    whole = Timeline.cards("c1", "t1", false, sliced_reader(false))

    assert normalize(sliced) == normalize(whole)
    assert sliced != []
    refute inspect(sliced) =~ "other"
  end

  test "limit keeps the first n rows after where, and none or zero keeps all" do
    rows = for i <- 1..5, do: %{"id" => "r#{i}", "node" => if(rem(i, 2) == 0, do: "a", else: "b")}

    assert Fields.take(rows, limit: 1) == [%{"id" => "r1", "node" => "b"}]
    assert Fields.take(rows, where: [{"node", "a"}], limit: 1) == [%{"id" => "r2", "node" => "a"}]
    assert length(Fields.take(rows, where: [{"node", "a"}], limit: 9)) == 2
    assert Fields.take(rows, where: [{"node", "zz"}], limit: 1) == []
    assert length(Fields.take(rows, limit: 0)) == 5
    assert length(Fields.take(rows, [])) == 5
  end
end
