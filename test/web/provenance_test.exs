defmodule PoliankaWeb.SessionLive.ProvenanceTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.SessionLive.Notes
  alias Polianka.EdgeLink.Native

  defp native_body(payload) do
    [e] = Native.entries(%{"type" => "user", "id" => "s1:user:abc", "payload" => payload})
    e
  end

  for actor <- ["agent", "system", nil], t <- ["some brand new text nobody classified", "Who waits on whom: a -> b"] do
    test "native row with actor #{inspect(actor)} is never a bubble: #{t}" do
      b = native_body(%{"text" => unquote(t), "actor" => unquote(actor)})
      assert {[%{kind: :minor}], ""} = Notes.user_split(b["text"], b, b["entry_id"])
    end
  end

  test "native human web prompt is a bubble, actor and via carried" do
    b = native_body(%{"text" => "please fix the build", "actor" => "human", "via" => "web"})
    assert b["actor"] == "human" and b["via"] == "web"
    assert {[], "please fix the build"} = Notes.user_split(b["text"], b, b["entry_id"])
  end

  test "TUI prompt (foreign_users shape) is a bubble" do
    b = native_body(%{"text" => "hi from the tui", "actor" => "human", "via" => "tui"})
    assert {[], "hi from the tui"} = Notes.user_split(b["text"], b, b["entry_id"])
  end

  test "a random new [foo] bar notice is not a bubble, native or legacy" do
    b = native_body(%{"text" => "[foo] bar happened"})
    assert {[_], ""} = Notes.user_split(b["text"], b, b["entry_id"])
    assert {[_], ""} = Notes.user_split("[foo] bar happened", %{"text" => "[foo] bar happened"}, "u:old")
  end

  test "notice text from a human still folds its notices, keeps her text" do
    assert {[_], "my words"} = Notes.user_split("✔ w1 complete\n\nmy words", %{"actor" => "human"}, "x")
  end

  test "legacy row without provenance keeps the classifier; jcode history row without actor is not" do
    assert {[], "plain old text"} = Notes.user_split("plain old text", %{}, "u:old")
    assert {[_], ""} = Notes.user_split("plain old text", %{}, "u:s1:user:hist:3:ab")
  end

  test "generic note uses first line and expands" do
    assert %{summary: "line one", exp: true} = Notes.generic("line one\nline two")
  end

  @bg1 "[2026-11-23T20:31:38.781Z] **Background task** `880096o47q` · `hub_worktree` · ✓ completed · 6.0s · exit 0\n\n```text\n{\"x\":1}\n```\n\n_Full output:_ `bg action=\"output\" task_id=\"880096o47q\"`"
  @bg2 "**Background task** `953364azon` · `run` (`ipython`) · ✓ completed · 9.3s · exit 0\n\n```text\nResult: 21 passed\n```"
  @ph "[polianka] h_01M851S0GS9BV3YJTE3GWRW1NK finished: {\"details\":{}}"

  for {name, txt} <- [timestamped_bg: @bg1, batch: @bg1 <> "\n\n" <> @bg2 <> "\n\n" <> @ph] do
    test "background notices never become a YOU bubble (#{name}), even marked human" do
      for body <- [%{"actor" => "human"}, %{}] do
        {notes, rest} = Notes.user_split(unquote(txt), body, "x")
        assert rest == ""
        assert notes != []
        assert Enum.all?(notes, &(&1.kind == :minor))
      end
    end
  end

  test "report chat: notices become muted note lines, only Lili's text is a you bubble" do
    raw = %{
      chat: [
        %{"kind" => "user", "id" => "x1", "body" => %{"text" => @bg1, "actor" => "human"}},
        %{
          "kind" => "user",
          "id" => "x2",
          "body" => %{
            "text" =>
              "<system-reminder>\n<polianka_presence>Lili is PRESENT</polianka_presence>\n</system-reminder>please redo the figure",
            "actor" => "human"
          }
        },
        %{"kind" => "assistant", "body" => %{"text" => "on it"}}
      ]
    }

    rows = PoliankaWeb.ReportLive.Model.chat(raw)
    assert Enum.count(rows, & &1.you) == 1
    assert [%{you: true, text: "please redo the figure"}] = Enum.filter(rows, & &1.you)
    assert Enum.count(rows, & &1.note) >= 2
    refute Enum.any?(rows, &(&1.you and &1.text =~ "Background task"))
  end
end
