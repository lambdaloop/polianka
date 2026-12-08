defmodule PoliankaWeb.QuestionSetSubmitTest do
  @moduledoc """
  A question set is answered by submitting the form the card renders. These tests take the rendered
  form for several card shapes, post what a browser posts (the first option of each question, and
  the text boxes, empty unless typed in), and run it through the same cleaning and checking the
  session page and the topic apply. A shape the form offers must be one the checker accepts.
  """
  use ExUnit.Case, async: true
  require Phoenix.LiveViewTest

  alias Polianka.Asks.AnswerCheck
  alias PoliankaWeb.SessionLive.Model

  @radio ~r/<input[^>]*type="radio"[^>]*name="([^"]+)"[^>]*value="([^"]*)"/
  @text ~r/<input[^>]*type="text"[^>]*name="(answers\[[^"]+\]\[text\])"/
  @field ~r/^answers\[(.+)\]\[(option|text)\]$/

  @keep [%{"id" => "a", "label" => "Keep"}, %{"id" => "b", "label" => "Drop"}]

  defp card(questions), do: %{"id" => "qs1", "status" => "open", "allow_partial" => true, "questions" => questions}

  defp render_card(a), do: Phoenix.LiveViewTest.render_component(&PoliankaWeb.SessionLive.Components.ask_card/1, a: a)

  # what the browser posts: the first radio of each question, and every text box (empty unless typed in)
  defp posted(html, typed \\ %{}) do
    radios = for [_, name, value] <- Regex.scan(@radio, html), do: {name, value}
    texts = for [_, name] <- Regex.scan(@text, html), do: {name, Map.get(typed, name, "")}
    Enum.uniq_by(radios, fn {name, _} -> name end) ++ texts
  end

  # the session page's answers/4: one cleaned entry per question, blank ones left out
  defp answers_of(params) do
    raw =
      Enum.reduce(params, %{}, fn {name, value}, acc ->
        case Regex.run(@field, name) do
          [_, qid, field] -> Map.update(acc, qid, %{field => value}, &Map.put(&1, field, value))
          nil -> acc
        end
      end)

    Model.clean_answers(raw)
  end

  defp submit(a, params), do: AnswerCheck.check(a, %{"answers" => answers_of(params)})

  test "a card of 8 questions with ids and option maps accepts a filled form" do
    qs = for i <- 1..8, do: %{"id" => "q#{i}", "question" => "Q#{i}?", "options" => @keep, "recommended" => "a"}
    a = card(qs)
    html = render_card(a)
    assert html =~ ">Answer</button>"

    assert {:ok, %{"answers" => answers}} = submit(a, posted(html, %{"answers[q3][text]" => "my own idea"}))
    assert map_size(answers) == 8
    assert answers["q3"] == %{"option" => "a", "text" => "my own idea"}
  end

  test "questions with plain string options, long ones included, accept the form" do
    qs = for i <- 1..8, do: %{"id" => "q#{i}", "question" => "Q#{i}?", "options" => ["Keep it as written", "Drop"]}
    a = card(qs)
    assert {:ok, _} = submit(a, posted(render_card(a)))
  end

  test "questions without an id accept the form the card renders" do
    qs = for _ <- 1..8, do: %{"question" => "Q?", "options" => @keep}
    a = card(qs)
    assert {:ok, _} = submit(a, posted(render_card(a)))
  end

  test "options with only a label accept the form the card renders" do
    qs =
      for i <- 1..8,
          do: %{"id" => "q#{i}", "question" => "Q?", "options" => [%{"label" => "Keep"}, %{"label" => "Drop"}]}

    a = card(qs)
    assert {:ok, _} = submit(a, posted(render_card(a)))
  end

  test "options with only text or value accept the form the card renders" do
    qs =
      for i <- 1..8,
          do: %{"id" => "q#{i}", "question" => "Q?", "options" => [%{"text" => "Keep"}, %{"value" => "Drop"}]}

    a = card(qs)
    assert {:ok, %{"answers" => answers}} = submit(a, posted(render_card(a)))
    assert answers["q1"] == %{"option" => "Keep", "text" => nil}
  end

  test "options given as a JSON string accept the form the card renders" do
    qs = for i <- 1..8, do: %{"id" => "q#{i}", "question" => "Q?", "options" => JSON.encode!(@keep)}
    a = card(qs)
    assert {:ok, _} = submit(a, posted(render_card(a)))
  end

  test "a partly answered card skips the blank questions and keeps the answered ones" do
    qs = for i <- 1..8, do: %{"id" => "q#{i}", "question" => "Q?", "options" => @keep}
    a = card(qs)

    params = posted(render_card(a)) |> Enum.reject(fn {name, _} -> name =~ ~r/q[4-8]/ end)
    assert {:ok, %{"answers" => answers}} = submit(a, params)
    assert answers["q5"] == %{"option" => nil, "text" => nil, "skipped" => true}
    assert answers["q1"] == %{"option" => "a", "text" => nil}
  end
end
