defmodule Polianka.Root.LateSweepTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.Server.{Infos, Sweeps}

  @ask %{
    "id" => "a1",
    "status" => "open",
    "kind" => "question",
    "session" => "s1",
    "created_at" => "2020-01-01T00:00:00Z",
    "options" => [%{"id" => "o1", "recommended" => true}],
    "recommended" => "o1"
  }

  defp st(read, emit), do: %{o: %{proposals: %{read: read, emit: emit}, now: fn -> System.os_time(:millisecond) end}}

  test "B191: a sweep while a conversion task still runs starts no second task" do
    me = self()

    read = fn "asks" ->
      send(me, {:read, self()})

      receive do
        :go -> []
      end
    end

    s = st(read, fn _, _, _ -> :ok end)
    Sweeps.run_late(s, %{})
    assert_receive {:read, task}
    Sweeps.run_late(s, %{})
    refute_receive {:read, _}, 200
    send(task, :go)
    assert_receive :late_finished
    assert {:noreply, _} = Infos.handle(:late_finished, s)
    Sweeps.run_late(s, %{})
    assert_receive {:read, task2}
    send(task2, :go)
  end

  test "B191: ids of a conversion whose write failed are given back" do
    {:noreply, s} = Infos.handle({:late_done, ["a1", "a2"]}, %{late_done: nil})
    assert {:noreply, %{late_done: done}} = Infos.handle({:late_undo, ["a1"]}, s)
    assert MapSet.to_list(done) == ["a2"]
  end

  test "B191: a failing emit reports the ids back and the task still finishes" do
    Process.flag(:trap_exit, true)
    Process.delete(:late_running)
    s = st(fn "asks" -> [@ask] end, fn _, _, _ -> raise "disk" end)
    Sweeps.run_late(s, %{})
    assert_receive {:late_done, ["a1"]}, 2_000
    assert_receive {:late_undo, ["a1"]}, 2_000
    assert_receive :late_finished, 2_000
  end
end
