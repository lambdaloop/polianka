defmodule PoliankaWeb.AnswerFormatTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Read.Timeline

  @action %{
    "id" => "a1",
    "status" => "answered",
    "takeaway" => "Run deploy jcode 572f8c2b26?",
    "irreversible_class" => "action",
    "options" => [%{"id" => "approve", "label" => "Approve"}, %{"id" => "deny", "label" => "Deny"}],
    "answer" => ~s({"actor":"human","at":"2026-11-22T02:35:01.355Z","option":"approve","text":null,"via":"web"})
  }

  @set %{
    "id" => "a2",
    "status" => "answered",
    "takeaway" => "Pick",
    "questions" => [
      %{"id" => "how", "question" => "How?", "options" => [%{"id" => "trunc", "label" => "Truncate"}]},
      %{
        "id" => "which",
        "question" => "Which?",
        "options" => [%{"id" => "living", "label" => "Living"}, %{"id" => "posts", "label" => "Posts"}]
      }
    ],
    "answer" => %{
      "actor" => "human",
      "at" => "2026-11-12T17:21:55.675Z",
      "option" => nil,
      "text" => nil,
      "via" => "web",
      "answers" => %{
        "how" => %{"option" => nil, "options" => ["trunc"], "text" => nil},
        "which" => %{"option" => nil, "options" => ["living", "posts"], "text" => "report cards"}
      }
    }
  }

  test "a stored answer map shows the option label and time, never the raw map" do
    {_k, _t, verdict} = Timeline.outcome(@action)
    assert verdict == "Approve"
    assert Timeline.decided_time(@action) == "02:35Z"
    html = render_component(&PoliankaWeb.SessionLive.Components.ask_outcome/1, a: @action)
    assert html =~ "Approve"
    assert html =~ "02:35"
    refute html =~ "%{"
    refute html =~ "actor"
  end

  test "a question set shows one line per question with labels and the note" do
    assert Timeline.answer_lines(@set) == [{"How?", "Truncate"}, {"Which?", "Living, Posts — report cards"}]
    {_k, _t, verdict} = Timeline.outcome(@set)
    assert verdict == "Truncate; Living, Posts — report cards"
    html = render_component(&PoliankaWeb.SessionLive.Components.ask_outcome/1, a: @set)
    assert html =~ "Which?"
    refute html =~ "%{"
  end

  test "answer lines look up question ids without creating atoms" do
    qid = "q_never_an_atom_" <> Integer.to_string(System.unique_integer([:positive]))
    other = qid <> "_unanswered"
    qs = [%{"id" => qid, "question" => "Why?"}, %{"id" => other, "question" => "And?"}]
    a = %{"questions" => qs, "answer" => %{"answers" => %{qid => %{"text" => "because"}}}}
    assert {"Why?", "because"} in Timeline.answer_lines(a)
    assert_raise ArgumentError, fn -> String.to_existing_atom(other) end
  end

  test "plain string, choice JSON and free text answers" do
    base = %{"options" => ["yes", "no"], "status" => "answered"}
    assert elem(Timeline.outcome(Map.put(base, "answer", "yes")), 2) == "yes"
    assert elem(Timeline.outcome(Map.put(base, "answer", ~s({"choice":"no"}))), 2) == "no"
    assert elem(Timeline.outcome(Map.put(base, "answer", %{"text" => "later"})), 2) == "later"
  end
end
