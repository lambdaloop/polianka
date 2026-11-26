defmodule Polianka.Edge.Commands.AsksTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Commands.Asks

  test "args merges the envelope keys over args" do
    assert %{"ask" => "a1", "option" => "o"} = Asks.args(%{"args" => %{"ask" => "x"}, "ask" => "a1", "option" => "o"})
  end

  test "grant answers need a human" do
    c = %{"actor" => "agent"}
    assert {:error, "refused: grant_needs_lili" <> _} = Asks.decide(c, %{"option" => "grant_once"}, false)
    assert :answer = Asks.decide(%{"actor" => "lili"}, %{"option" => "grant_once"}, false)
  end

  test "access and action cards need Lili or a delegation" do
    a = %{"irreversible_class" => "access", "option" => "allow"}
    assert {:error, "refused: access_needs_lili"} = Asks.decide(%{"actor" => "agent"}, a, false)
    assert :answer = Asks.decide(%{"actor" => "lili"}, a, false)

    assert :answer =
             Asks.decide(%{"actor" => "agent"}, Map.merge(a, %{"actor" => "manager", "via" => "delegation"}), false)
  end

  test "project root auto answer applies to access cards" do
    a = %{
      "irreversible_class" => "access",
      "option" => "allow",
      "actor" => Polianka.ProjectRoots.auto_by(),
      "via" => "project_root"
    }

    assert :answer = Asks.decide(%{"actor" => "core"}, a, false)
  end

  test "an action card with an unknown option is invalid" do
    assert {:error, "invalid_args: option must be one of" <> _} =
             Asks.decide(%{"actor" => "lili"}, %{"irreversible_class" => "action", "option" => "nope"}, false)
  end

  test "broker cards are answered by the broker" do
    assert :broker = Asks.decide(%{"actor" => "lili"}, %{"option" => "x"}, true)
  end
end
