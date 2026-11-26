defmodule Polianka.Jcode.SandboxKeepTest do
  use ExUnit.Case, async: true
  alias Polianka.Jcode.Daemon
  alias Polianka.Session.Server

  test "a new release path or a runtime socket is not a sandbox change; a missing mask is" do
    rec = ["/nvme1/b/releases/310db13-20261123185500/releases/COOKIE", "/run/user/1/jcode.sock", "/h/.ssh"]
    want = ["/nvme1/b/releases/4b49cb5-20261123192100/releases/COOKIE", "/run/user/1/other.sock", "/h/.ssh"]
    assert Daemon.missing_masks(rec, want) == []
    assert Daemon.missing_masks(rec, want ++ ["/h/.netrc"]) == ["/h/.netrc"]
    # an extra mask in the running sandbox is safe
    assert Daemon.missing_masks(rec ++ ["/h/.netrc"], want) == []
  end

  test "processes of the run other than the daemon count as the session's; the daemon does not" do
    run = Path.join(System.tmp_dir!(), "pe-keep-#{System.unique_integer([:positive])}")
    File.mkdir_p!(run)

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        args: ["-c", "exec sleep 30"],
        env: [{~c"JCODE_RUNTIME_DIR", String.to_charlist(run)}]
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)

    on_exit(fn ->
      System.cmd("kill", ["-9", to_string(pid)])
      File.rm_rf(run)
    end)

    # the sh -> sleep exec changes the cmdline, and /proc/<pid>/environ reads empty mid-exec
    Polianka.TestWait.until(fn -> match?([{_, "sleep 30"}], Daemon.child_procs(run)) end, 20_000)
    assert [{_, "sleep 30"}] = Daemon.child_procs(run)
    # note_lost scans /proc for the run's processes; a scan that races a dying process under load
    # records nothing, so ask again until the note file exists
    Polianka.TestWait.until(
      fn ->
        Daemon.note_lost(run, "its sandbox changed (masks)")
        File.exists?(Path.join(run, "relaunch-note.json"))
      end,
      20_000
    )

    note = Daemon.take_lost_note(run)
    assert note["procs"] == ["sleep 30"]
    assert Daemon.take_lost_note(run) == nil
    line = Daemon.lost_text(note)
    assert line =~ "Your sandbox was relaunched because its sandbox changed (masks)"
    assert line =~ "These processes were ended and are not restarted"
    assert line =~ "`sleep 30` (started "
  end

  test "the lost-process line joins a queued resume note, else is queued alone" do
    note = %{"why" => "its access changed", "procs" => ["python -m ipykernel"]}
    d = %{id: "s1", follow_ups: :queue.new()}
    assert [%{"text" => t, "actor" => "system"}] = :queue.to_list(Server.lost_notice(d, note).follow_ups)
    assert t =~ "ipykernel"
    d = %{d | follow_ups: :queue.from_list([%{"text" => "RESUME", "resume" => true}])}
    assert [%{"text" => t2}] = :queue.to_list(Server.lost_notice(d, note).follow_ups)
    assert t2 =~ ~r/gone .*\nRESUME$/s
    assert Server.lost_notice(d, nil) == d
  end
end
