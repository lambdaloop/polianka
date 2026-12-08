defmodule Polianka.Session.ResumeTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server
  alias Polianka.Session.Server.Resume

  defp d(cwd), do: %Server.Data{id: "s1", jsid: "j1", link: nil, cwd: cwd, git: "git", turns: 4, bg: MapSet.new(["t1"])}
  defp queued(d), do: :queue.to_list(d.follow_ups)

  setup do
    dir = Path.join(System.tmp_dir!(), "bf4-resume-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("git", ["init", "-q", dir])
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  test "daemon relaunch mid-turn queues a resume naming the lost background tasks", %{dir: dir} do
    d =
      Server.queue_resume(d(dir), %{
        "jsid" => "j1",
        "working" => true,
        "bg" => ["t1", "t2"],
        "bg_names" => %{"t1" => "cargo build"}
      })

    assert [%{"text" => t, "resume" => true}] = queued(d)
    assert t =~ "[polianka] The system reloaded; your turn was interrupted"
    assert t =~ "did not survive: cargo build, t2"
    assert t =~ "do not redo a side effect blindly"
    assert MapSet.size(d.bg) == 0
  end

  test "D2: a second relaunch replaces the queued resume note, human messages stay", %{dir: dir} do
    saved = %{"jsid" => "j1", "working" => true, "bg" => ["t1"]}
    d1 = Server.queue_resume(%{d(dir) | follow_ups: :queue.from_list([%{"text" => "hi", "actor" => "human"}])}, saved)
    d2 = Server.queue_resume(d1, Map.put(saved, "bg", ["t2"]))
    assert [%{"resume" => true, "text" => t}, %{"text" => "hi"}] = queued(d2)
    assert t =~ "t2" and not (t =~ "t1")
  end

  test "an idle session with lost tasks is resumed; one with nothing outstanding is not", %{dir: dir} do
    assert [%{"text" => t}] = queued(Server.queue_resume(d(dir), %{"jsid" => "j1", "bg" => ["t9"]}))
    assert t =~ "was restarted." and t =~ "t9"
    assert queued(Server.queue_resume(d(dir), %{"jsid" => "j1"})) == []
  end

  test "uncommitted files never resume a session or appear in the resume note", %{dir: dir} do
    File.write!(Path.join(dir, "wip.txt"), "x")
    assert queued(Server.queue_resume(d(dir), %{"jsid" => "j1"})) == []
    assert [%{"text" => t}] = queued(Server.queue_resume(d(dir), %{"jsid" => "j1", "working" => true}))
    refute t =~ "uncommitted"
    refute t =~ "wip.txt"
  end

  test "a TUI prompt is credited as human input for the gates" do
    d0 = %Server.Data{id: "s1", jsid: "j1", link: nil, subs: %{make_ref() => self()}}
    d = Server.foreign_users(d0, [%{"role" => "user", "content" => "mark it done"}])
    assert %{"text" => "mark it done", "at" => at} = Map.get(d, :last_human)
    assert is_integer(at)
    assert Map.get(d, :turn_actor) == "human"
    assert_received {:session_event, "s1", %{"ev" => "user", "actor" => "human", "via" => "tui"}}
  end

  test "an access-grant relaunch is never a failed turn: it resumes the cut turn with a grant note", %{dir: dir} do
    saved = %{"jsid" => "j1", "working" => true, "relaunch" => "the access granted to you"}
    refute Server.lost_turn?(saved, :launched)
    assert Server.lost_turn?(Map.delete(saved, "relaunch"), :launched)
    refute Server.lost_turn?(Map.delete(saved, "relaunch"), :reattached)
    assert [%{"text" => t, "resume" => true}] = queued(Server.queue_resume(d(dir), saved))
    assert t =~ "Your sandbox was relaunched to apply the access granted to you"
    assert t =~ "Continue where you left off"
    refute t =~ "daemon was restarted"
  end

  test "a cut turn's poke names the time and the tool in flight, and says its result was lost" do
    at = ~U[2026-12-08 19:30:05Z]

    assert Resume.cut_text("bash", at) ==
             "[polianka] The system reloaded; your turn was interrupted at 19:30:05Z during `bash`. Continue where you left off. The `bash` call's result was lost: check its effect before running it again."

    assert Resume.cut_text(nil, at) ==
             "[polianka] The system reloaded; your turn was interrupted at 19:30:05Z. Continue where you left off."

    assert t = Resume.resume_note(true, [], %{"tool" => "read", "since" => "2026-12-08T19:30:05Z"})
    assert t =~ "interrupted at 19:30:05Z during `read`"
    refute Resume.resume_note(true, [], nil, []) =~ "call whose result"
  end

  test "one cut poke goes out for the cut turn: it replaces an older one and stays ahead of a human message", %{
    dir: dir
  } do
    d0 = %{d(dir) | follow_ups: :queue.from_list([%{"text" => "hi", "actor" => "human"}])}
    d1 = Resume.queue_cut(d0, "bash", ~U[2026-12-08 19:30:05Z])
    d2 = Resume.queue_cut(d1, "read", ~U[2026-12-08 19:31:00Z])
    assert [%{"resume" => true, "text" => t}, %{"text" => "hi"}] = queued(d2)
    assert t =~ "during `read`" and not (t =~ "`bash`")
    assert t =~ "at 19:31:00Z"
  end

  test "a relaunch with a reason names the reason in the cut poke, not the daemon", %{dir: dir} do
    saved = %{"jsid" => "j1", "working" => true, "relaunch" => "the jcode update"}
    assert [%{"text" => t}] = queued(Server.queue_resume(d(dir), saved))
    assert t =~ "Your sandbox was relaunched to apply the jcode update; your turn was interrupted"
    refute t =~ "daemon"
  end
end
