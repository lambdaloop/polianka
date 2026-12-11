defmodule PoliankaWeb.QuestionCardTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.SessionLive.Components

  defp set do
    %{
      "id" => "qs1",
      "takeaway" => "Two things",
      "status" => "open",
      "allow_partial" => true,
      "questions" => [
        %{
          "id" => "where",
          "question" => "Where does it live?",
          "options" => [
            %{"id" => "tab", "label" => "A tab"},
            %{"id" => "page", "label" => "Its own page", "consequence" => "one more route"}
          ],
          "recommended" => "page"
        },
        %{"id" => "avoid", "question" => "Anything to avoid?", "options" => ["x", "y"]},
        %{
          "id" => "must",
          "question" => "Must answer",
          "skip" => false,
          "allow_free_text" => false,
          "options" => ["p", "q"]
        }
      ]
    }
  end

  test "the recommended pick comes first, labelled, with its reason, and already chosen" do
    html = render_component(&Components.ask_card/1, a: set())
    [q1 | _] = String.split(html, ~s(data-q="avoid"))

    assert q1 =~ "★ <b>Recommended:</b> Its own page · one more route"
    {page, _} = :binary.match(q1, ~s(value="page"))
    {tab, _} = :binary.match(q1, ~s(value="tab"))
    assert page < tab
    assert q1 =~ ~r/value="page"\s+checked/
    refute q1 =~ ~r/value="tab"\s+checked/
    assert q1 =~ ~s(class="rec">Recommended)
    assert html =~ "Recommended picks are chosen · 2 optional"
  end

  test "optional questions are easy to skip, own words only where allowed, one Answer" do
    html = render_component(&Components.ask_card/1, a: set())
    [_, rest] = String.split(html, ~s(data-q="avoid"))
    [q2, q3] = String.split(rest, ~s(data-q="must"))

    assert q2 =~ "Skip this one" and q2 =~ ~r/value=""\s+checked/
    assert q2 =~ ~s(name="answers[avoid][text]") and q2 =~ "In my own words"
    refute q3 =~ "Skip this one"
    refute q3 =~ "answers[must][text]"
    assert length(String.split(html, ">Answer</button>")) == 2
    refute html =~ ~s(type="radio" name="answers[where][option]" value="page" class)
  end

  test "a single question with a recommendation shows big rows, recommended first, a tap answers" do
    a = %{
      "id" => "a1",
      "takeaway" => "Ship it?",
      "status" => "open",
      "options" => [
        %{"id" => "wait", "label" => "Wait"},
        %{"id" => "ship", "label" => "Ship", "consequence" => "live today"}
      ],
      "recommended" => "ship"
    }

    html = render_component(&Components.ask_card/1, a: a)
    assert html =~ "★ <b>Recommended:</b> Ship · live today"
    {ship, _} = :binary.match(html, ~s(phx-value-answer="ship"))
    {wait, _} = :binary.match(html, ~s(phx-value-answer="wait"))
    assert ship < wait
    assert html =~ ~s(class="qc-row recr")
    assert html =~ "In my own words" and html =~ ~s(name="answer")
  end
end
