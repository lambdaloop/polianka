defmodule PoliankaWeb.CardActionsTest do
  use ExUnit.Case, async: false
  alias Polianka.Topic
  alias PoliankaWeb.Actions.Sessions
  alias PoliankaWeb.{Fixtures, Read}

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    c = Fixtures.seed_topic()
    # starts the topic on demand, as a page read would
    {:ok, _} = Read.table(c.topic, "sessions", [])
    {:ok, c}
  end

  defp card(c) do
    {:ok, rows} = Read.table(c.topic, "session_cards", [])
    Enum.find(rows, &(&1["sid"] == c.child))
  end

  test "Lili's pick records once and sends the session one message per choice and option", c do
    {:ok, _} =
      Topic.append(c.topic, [
        Fixtures.ev(c.child, "card.choice_added", %{
          "sid" => c.child,
          "cid" => "ch_1",
          "text" => "Which plot",
          "options" => ["bar", "line"],
          "chosen" => "line"
        })
      ])

    assert {:error, {:bad_arg, _}} = Sessions.pick_choice(c.child, "ch_1", "pie")
    assert {:error, :not_found} = Sessions.pick_choice(c.child, "ch_nope", "bar")
    assert {:error, {:bad_arg, _}} = Sessions.pick_choice(c.child, %{"x" => 1}, "bar")

    {:ok, id} = Sessions.pick_choice(c.child, "ch_1", "bar")
    {:ok, cmd} = Topic.get_command(c.topic, id)
    assert cmd["op"] == "rpc"
    assert cmd["args"]["rpc"]["message"] =~ ~s(Lili picked "bar" for your choice "Which plot")
    assert cmd["idem_key"] == "pick:#{c.child}:ch_1:bar"

    # a second tap: same command, no second pick event
    assert {:ok, ^id} = Sessions.pick_choice(c.child, "ch_1", "bar")
    assert [%{"picked" => %{"option" => "bar", "by" => "lili"}}] = card(c)["choices"]
  end

  test "Lili's brief edit keeps the history with who wrote it", c do
    {:ok, _} =
      Topic.append(c.topic, [
        Fixtures.ev(c.child, "card.brief_set", %{"sid" => c.child, "text" => "agent brief", "by" => "agent"})
      ])

    assert {:ok, _} = Sessions.edit_brief(c.child, "  Lili   brief ")
    assert {:error, {:bad_arg, _}} = Sessions.edit_brief(c.child, " ")
    assert {:error, {:bad_arg, _}} = Sessions.edit_brief(c.child, ["x"])
    row = card(c)
    assert row["brief"] == "Lili brief"
    assert Enum.map(row["briefs"], & &1["by"]) == ["lili", "agent"]
  end
end
