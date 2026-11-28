defmodule Polianka.Asks.AnswerCheckTest do
  use ExUnit.Case, async: true
  alias Polianka.Asks.AnswerCheck, as: C

  @opts [%{"id" => "a", "label" => "A"}, %{"id" => "b", "label" => "B"}]

  test "option must be one of the card's options" do
    assert {:error, "option must be one of a, b"} = C.check(%{"options" => @opts}, %{"option" => "z"})
    assert {:ok, _} = C.check(%{"options" => @opts}, %{"option" => "a"})
  end

  test "free text off: an option is required" do
    assert {:error, "option required" <> _} =
             C.check(%{"options" => @opts, "allow_free_text" => false}, %{"text" => "hi"})

    assert {:ok, _} = C.check(%{"options" => @opts}, %{"text" => "hi"})
  end

  test "an answer text that is not text is treated as no text instead of crashing" do
    assert {:error, _} = C.check(%{"options" => @opts, "allow_free_text" => false}, %{"text" => 42})
    assert {:error, _} = C.check(%{"options" => @opts}, %{"text" => %{"x" => 1}})
    assert {:ok, _} = C.check(%{"options" => @opts}, %{"option" => "a", "text" => 42})
  end

  test "review edit/reject need a note" do
    ask = %{"kind" => "review", "options" => ~w(accept edit reject)}
    assert {:error, "edit/reject need a note"} = C.check(ask, %{"option" => "edit"})
    assert {:ok, _} = C.check(ask, %{"option" => "reject", "text" => "no"})
    assert {:ok, _} = C.check(ask, %{"option" => "accept"})
  end

  test "question sets: every question, known ids and options, one unless multi" do
    ask = %{
      "questions" => [
        %{"id" => "q1", "options" => ["x", "y"], "allow_free_text" => false},
        %{"id" => "q2", "multi" => true, "options" => ["m", "n"]}
      ]
    }

    assert {:error, "answers: unknown question q9"} = C.check(ask, %{"answers" => %{"q9" => "x"}})
    assert {:error, "answers.q1: option must be" <> _} = C.check(ask, %{"answers" => %{"q1" => "z", "q2" => "m"}})

    assert {:error, "answers.q1: an option is required"} =
             C.check(ask, %{"answers" => %{"q1" => %{"text" => "t"}, "q2" => "m"}})

    assert {:error, "answers.q2: an option or text" <> _} = C.check(ask, %{"answers" => %{"q1" => "x"}})

    assert {:ok, %{"answers" => %{"q1" => %{"option" => "x"}, "q2" => %{"options" => ["m", "n"]}}}} =
             C.check(ask, %{"answers" => %{"q1" => "x", "q2" => %{"options" => ["m", "n"]}}})

    assert {:error, "answers: this ask is not a question set"} = C.check(%{"options" => @opts}, %{"answers" => %{}})
  end
end
