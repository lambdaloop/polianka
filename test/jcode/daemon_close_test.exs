defmodule Polianka.Jcode.DaemonCloseTest do
  use ExUnit.Case, async: false

  alias Polianka.Jcode.Daemon

  @moduletag :tmp_dir

  # A run's processes (found by JCODE_RUNTIME_DIR in their environment) are ended by reap, and the resume note written
  # before names each of them: command, start time and the tail of its output.
  test "reap ends the background processes of a run and the note names them", %{tmp_dir: root} do
    run = Path.join(root, "run")
    File.mkdir_p!(run)
    out = Path.join(root, "train.log")
    File.write!(out, "epoch 1\nepoch 2 loss 0.31\n")

    {_, 0} =
      System.cmd("sh", [
        "-c",
        "JCODE_RUNTIME_DIR=\"$1\" setsid -f sleep 31 >> \"$2\" 2>&1 </dev/null",
        "sh",
        run,
        out
      ])

    Polianka.TestWait.until(fn -> match?([{_, "sleep 31"}], Daemon.child_procs(run)) end, 20_000)

    Daemon.note_lost(run, "its manager closed")
    note = Daemon.take_lost_note(run)

    assert %{
             "why" => "its manager closed",
             "details" => [%{"cmd" => "sleep 31", "started" => started, "tail" => tail}]
           } = note

    assert is_binary(started)
    assert tail =~ "epoch 2 loss 0.31"

    text = Daemon.lost_text(note)
    assert text =~ "its manager closed"
    assert text =~ "`sleep 31`"
    assert text =~ "last output"
    assert text =~ "not restarted"

    Daemon.reap(run)
    Polianka.TestWait.until(fn -> Daemon.child_procs(run) == [] end, 10_000)
    assert Daemon.child_procs(run) == []
  end
end
