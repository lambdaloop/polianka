defmodule PoliankaWeb.DecisionsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Components.Decisions

  defp ask(id, created, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "status" => "open",
        "takeaway" => "take #{id}",
        "question" => "q #{id}",
        "options" => ["yes", "no"],
        "node" => "s_child",
        "topic" => "t_1",
        "created" => created
      },
      extra
    )
  end

  test "nothing open renders nothing" do
    assert render_component(&Decisions.chip/1, open: [ask("a1", "2026-01-01T00:00:00Z", %{"status" => "answered"})]) ==
             ""
  end

  test "counts open asks only, oldest first, with the asking session, answer buttons and a jump link" do
    html =
      render_component(&Decisions.chip/1,
        open: [
          ask("a2", "2026-01-02T00:00:00Z"),
          ask("a1", "2026-01-01T00:00:00Z"),
          ask("a3", "2026-01-03T00:00:00Z", %{"status" => "denied"}),
          ask("a1", "2026-01-01T00:00:00Z")
        ],
        names: %{"s_child" => "worker-x"},
        nid: "s_root",
        tid: "t_1"
      )

    assert html =~ ~s(data-n="2")
    assert html =~ ~s(<b class="dec-n">2</b>)
    {i1, _} = :binary.match(html, "dec-a1")
    {i2, _} = :binary.match(html, "dec-a2")
    assert i1 < i2
    refute html =~ "dec-a3"
    assert html =~ "worker-x"
    assert html =~ ~s(href="#cask-a1")
    assert html =~ ~s(id="dask-a1")
    assert html =~ ~s(phx-click="answer")
    assert html =~ ~s(phx-value-answer="yes")
  end

  test "own asks get no session label" do
    html =
      render_component(&Decisions.chip/1,
        open: [ask("a1", "2026-01-01T00:00:00Z", %{"node" => "s_me"})],
        nid: "s_me",
        names: %{"s_me" => "me"}
      )

    refute html =~ ~s(class="dec-from")
  end

  test "B33: non-blocking asks fold under Open questions with a quiet badge" do
    html =
      render_component(&Decisions.chip/1,
        open: [ask("a1", "2026-01-01T00:00:00Z"), ask("q1", "2026-01-02T00:00:00Z", %{"blocking" => 0})]
      )

    assert html =~ ~s(data-n="1")
    assert html =~ ~s(data-nq="1")
    assert html =~ "Open questions"
    assert html =~ "not urgent"
    {i, _} = :binary.match(html, "dec-quiet")
    {j, _} = :binary.match(html, "dec-q1")
    assert i < j
    only = render_component(&Decisions.chip/1, open: [ask("q1", "2026-01-02T00:00:00Z", %{"blocking" => false})])
    refute only =~ "dec-dot"
    assert only =~ "+1"
  end
end
