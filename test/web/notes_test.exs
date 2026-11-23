defmodule PoliankaWeb.NotesHarnessTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.SessionLive.{Components, Notes}

  @agent "Agent rhino finished their work and is ready for more.\n\nLane plan:\nl1c-topic: 1/1 completed\n\nFinal response:\nI've closed the `l1c-topic` todo."
  @await "🐝 **Swarm await finished**\n\nAwait satisfied. Matched 1 member: whale\n\nMember statuses:\n  ✓ whale (ready)"
  @bg_ok "**Background task** `846096jihn` · `ipython` · ✓ completed · 15.7s · exit 0\n\n```text\nok\n```"
  @bg_fail "**Background task** `9a` · `build` (`ipython`) · ✗ failed · 2.0s · exit 1\n\n```text\nboom\n```"
  @todo "[2026-11-22T03:00:00Z] You have 2 incomplete todos. Continue working, or update the todo tool.\nActionable todos:\n- \"Run full suite\"\n- \"Verify defaults\""
  @rem "<system-reminder>\n# Session Context\nDate: 2026-11-21\n</system-reminder>"

  defp render(text) do
    render_component(&Components.entry/1, e: %{kind: "user", entry_id: "x1", body: %{text: text}}, id: "e-x1")
  end

  test "every polianka system line is a notice, never a user bubble" do
    assert %{k: "action", label: "action", summary: "hot reload polianka-elixir ✓ healthy (41s)" <> _} =
             Notes.harness_view("[polianka action] hot reload polianka-elixir ✓ healthy (41s). Log: dev/x.log.")
    assert %{k: "answer"} = Notes.harness_view("[polianka answer] a_1\nLili chose allow\n(answered via web)")
    assert %{k: "watch"} = Notes.harness_view("[polianka watch] rehearsal-watch — DONE")
    assert %{k: "note", label: "polianka"} =
             Notes.harness_view("[polianka] relay-check needs the manager (blocked, failed ...). Act on it:\n- x")
    assert %{k: "report", label: "relay-check · report (done)", text: "RELAY-OK"} =
             Notes.harness_view("[polianka] report from relay-check (done):\nRELAY-OK")
    assert %{k: "msg", from: "jcode"} =
             Notes.harness_view("[polianka] message from jcode (reply with hub_send to \"jcode\"):\nhi")
    assert %{k: "action"} = Notes.harness_view("[2026-11-23T03:00:00Z] [polianka action] deploy ✗ failed")
    for t <- ["[polianka action] x", "[polianka] report from a (done):\ny"] do
      assert {[_], ""} = Notes.harness_split(t)
      refute render(t) =~ ~s(class="entry user")
    end
  end

  test "classifies harness notifications" do
    assert %{k: "agent", summary: "rhino finished" <> _} = Notes.harness_view(@agent)
    assert %{k: "agent", label: "swarm await finished"} = Notes.harness_view(@await)
    assert %{k: "bg", err: false, summary: "846096jihn · ipython · ✓ completed" <> _} = Notes.harness_view(@bg_ok)
    assert %{k: "bg", err: true} = Notes.harness_view(@bg_fail)
    assert %{k: "todo", summary: "2 incomplete · Run full suite, Verify defaults"} = Notes.harness_view(@todo)
    assert %{k: "agent", label: "message", summary: "hippo · Moved: guard files" <> _} =
             Notes.harness_view("DM from hippo: Moved: guard files are now in var/wt/guard.\nDone: shell.")
    assert %{k: "agent", label: "broadcast"} = Notes.harness_view("[2026-11-22T05:15:13Z] Broadcast from tigress: rebase on main")
    assert Notes.harness_view("DM me later about the guard") == nil
    assert %{k: "resume"} = Notes.harness_view("Resume your task. Your last turn stopped on an error.")
    assert %{k: "todo", label: "lane updated"} = Notes.harness_view("[lane updated by coordinator] Your todo list changed.")
  end

  test "real user messages stay bubbles" do
    for t <- ["do a long job", "Agent rhino is slow, check it", "You have 2 cats"] do
      assert Notes.harness_split(t) == {[], t}
      assert render(t) =~ ~s(class="entry user")
    end
  end

  test "system reminders split from a real message" do
    assert {[%{k: "sysrem", summary: "session context"}], "hello there"} = Notes.harness_split(@rem <> "hello there")
    html = render(@rem <> "hello there")
    assert html =~ "mnr-sysrem" and html =~ ~s(<div class="bubble">)
  end

  test "harness messages render as notes, not bubbles" do
    for t <- [@agent, @await, @bg_ok, @bg_fail, @todo, @rem, @rem <> @todo] do
      html = render(t)
      assert html =~ "entry mnr"
      refute html =~ ~s(class="bubble")
    end
    assert render(@bg_fail) =~ "mnr-err"
  end
  test "a batch of queued hub notices is all notes; Lili's paragraph stays a bubble" do
    batch = "✔ parity-recheck complete\n\n✔ msg-latency complete: done\n\n" <>
      ~s<[polianka] message from polianka-elixir (reply with hub_send to "polianka-elixir"):\nComplete gate fixed.\n\nSecond paragraph.>
    {notes, rest} = Notes.harness_split(batch)
    assert rest == ""
    assert [%{k: "session"}, %{k: "session"}, %{label: label}] = notes
    assert label =~ "polianka-elixir"
    html = render(batch)
    refute html =~ ~s(class="entry user")
    assert {[%{k: "session"}], "please look at this"} = Notes.harness_split("✔ x complete\n\nplease look at this")
    assert render("✔ x complete") =~ "entry mnr"
  end
end
