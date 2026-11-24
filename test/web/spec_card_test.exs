defmodule PoliankaWeb.SpecCardTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Components.SpecCard

  @ask %{
    "id" => "a_spec1",
    "node" => "s_b1",
    "topic" => "t_1",
    "status" => "open",
    "takeaway" => "Approve build spec: Jobs sheet",
    "irreversible_class" => "build_spec",
    "options" => [%{"id" => "approve", "label" => "Approve"}, %{"id" => "edit", "label" => "Edit"}, %{"id" => "reject", "label" => "Reject"}],
    "gate" => %{
      "module" => "spec",
      "spec_path" => "dev/specs/jobs-sheet.md",
      "card" => %{
        "title" => "Jobs sheet",
        "goal" => "Show running jobs",
        "phases" => ["Calm list", "Job sheet"],
        "done_when" => ["mix test passes"],
        "out_of_scope" => ["TS host"],
        "files" => ["lib/a.ex"]
      }
    }
  }

  test "spec? and the popup shows the whole spec with approve/reject" do
    assert SpecCard.spec?(@ask)
    refute SpecCard.spec?(%{"irreversible_class" => "upload"})
    v = SpecCard.view(@ask, text: "---\ntitle: x\n---\n# Jobs sheet\n\nThe **whole** spec body.")
    assert Enum.map(v.options, & &1.id) == ["approve", "reject"]
    html = render_component(&SpecCard.popup/1, v: v)
    assert html =~ "spec-pop"
    assert html =~ "Jobs sheet"
    assert html =~ "Show running jobs"
    assert html =~ "Calm list"
    assert html =~ "mix test passes"
    assert html =~ "TS host"
    assert html =~ "<strong>whole</strong>"
    assert html =~ "/frag/spec/a_spec1/answer"
  end

  test "a revised spec leads with the delta and folds the unchanged summary" do
    a = put_in(@ask, ["gate", "card", "delta"], %{"added" => ["new line"], "removed" => ["old line"]})
    html = render_component(&SpecCard.popup/1, v: SpecCard.view(a, text: "# Jobs sheet"))
    {d, _} = :binary.match(html, "Changed since you approved it")
    {c, _} = :binary.match(html, "Calm list")
    assert d < c
    assert html =~ ~r/<details class="spec-sum" data-spec-sum[^>]*>\s*<summary>Unchanged summary/
    refute html =~ ~r/<details class="spec-full"[^>]* open/
  end

  test "read_spec stays inside dev/" do
    assert SpecCard.read_spec("/tmp", "../etc/passwd") == nil
    assert SpecCard.read_spec("/tmp", "/etc/passwd") == nil
  end

  test "a spec ask card in the chat opens the spec popup on click" do
    html =
      render_component(&PoliankaWeb.SessionLive.Components.ask_card/1,
        a: Map.put(@ask, "question", "Approve?"),
        node: "s_b1",
        tid: "t_1"
      )

    assert html =~ ~s(data-pop="/frag/spec/a_spec1?node=s_b1")
  end
end
