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
end
