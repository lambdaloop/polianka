defmodule Polianka.Session.ForeignStatusTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server
  alias Polianka.Session.Server.{Fanout, Frames, History}

  # status rows are published through Session.Emit (not subs): the state shows each publish as
  # last_status, and status_seq moves once per published status
  defp d(home \\ nil), do: %Server.Data{id: "s1", jsid: "j1", link: nil, home: home, subs: %{}}

  test "a turn another client starts shows working from its first text, and only once" do
    d1 = History.foreign_activity(d(), %{"ev" => "text_delta", "text" => "hi"}, :idle)
    assert d1.last_status == {"working", "thinking"}
    assert d1.foreign_turn == true
    seq = d1.status_seq

    d2 = History.foreign_activity(d1, %{"ev" => "text_delta", "text" => "more"}, :idle)
    assert d2.status_seq == seq
    assert d2.last_status == {"working", "thinking"}
  end

  test "a jcode snapshot that says running while idle shows working" do
    d1 = History.foreign_activity(d(), %{"ev" => "session_status", "status" => "running"}, :idle)
    assert d1.last_status == {"working", "thinking"}
    assert d1.foreign_turn == true
  end

  test "a foreign turn that starts after the row was idle turns it working again" do
    d1 = d() |> Map.put(:last_status, {"idle", "done: built it"}) |> Map.put(:status_seq, 3)
    d2 = History.foreign_activity(d1, %{"ev" => "text_delta", "text" => "next"}, :idle)
    assert d2.last_status == {"working", "thinking"}
    assert d2.status_seq == 4
  end

  test "a jcode idle snapshot mid-turn does not flip the row; an ended foreign turn goes idle once" do
    ev = %{"ev" => "session_status", "status" => "idle"}
    # a snapshot publishes no status by itself, so a working row stays working while the turn runs
    assert Server.status_for(d(), ev) == nil

    # the frame path ends the foreign turn: one idle status, before any queued follow-up starts
    home = Path.join(System.tmp_dir!(), "pe-fs-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(home) end)

    d1 =
      d(home)
      |> Map.put(:foreign_turn, true)
      |> Map.put(:last_status, {"working", "thinking"})
      |> Map.put(:status_seq, 1)

    d2 = Frames.frame(ev, :idle, d1) |> Tuple.to_list() |> List.last()
    assert d2.foreign_turn == false
    assert {"idle", _} = d2.last_status
    assert d2.status_seq == 2

    # emit_idle dedupes: an idle row that is already idle publishes nothing
    assert Fanout.emit_idle(d2) == d2
  end

  test "text while the session is working is the hub's own turn: no foreign status here" do
    d1 = History.foreign_activity(d(), %{"ev" => "text_delta", "text" => "x"}, :working)
    refute Map.get(d1, :last_status)
    refute Map.get(d1, :foreign_turn)
  end
end
