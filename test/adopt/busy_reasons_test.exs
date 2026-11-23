defmodule Polianka.Adopt.BusyReasonsTest do
  use ExUnit.Case, async: true
  alias Polianka.Adopt.TsTopic

  @id "s1"
  defp r(f), do: TsTopic.reasons(Map.merge(%{"id" => @id, "status" => "idle"}, f), nil, [], [], @id)

  test "an armed watch does not block the switch" do
    assert TsTopic.reasons(%{"status" => "idle"}, nil, [], [%{"owner" => @id, "state" => "armed"}], @id) == []
  end

  test "a manager waiting only on an open action card does not block" do
    card = %{"session" => @id, "status" => "open", "blocking" => true, "irreversible_class" => "action"}
    assert TsTopic.reasons(%{"status" => "waiting_ask"}, nil, [card], [], @id) == []
  end

  test "an open blocking question still blocks" do
    q = %{"session" => @id, "status" => "open", "blocking" => true}
    assert TsTopic.reasons(%{"status" => "waiting_ask"}, nil, [q], [], @id) == [{:status, "waiting_ask"}, :ask]
  end

  test "an answered but undelivered card still blocks" do
    a = %{"session" => @id, "status" => "answered", "irreversible_class" => "action"}
    assert TsTopic.reasons(%{"status" => "idle"}, nil, [a], [], @id) == [:ask]
  end

  test "working, mid-turn and pending input still block" do
    assert r(%{"status" => "working"}) == [{:status, "working"}]
    assert r(%{"interrupted" => %{"mid_turn" => true}}) == [:mid_turn]
    assert r(%{"pending_inputs" => ["x"]}) == [:pending_inputs]
  end

  test "an ipykernel process is a kernel, other children are not" do
    port = Port.open({:spawn_executable, "/bin/bash"}, [args: ["-c", "exec -a ipykernel_launcher sleep 30"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    # the port reports the pid before bash has exec'd into the renamed process
    assert Enum.any?(1..100, fn _ -> TsTopic.kernel?(pid) or (Process.sleep(20); false) end)
    refute TsTopic.kernel?(String.to_integer(System.pid()))
    Port.close(port)
    System.cmd("kill", [to_string(pid)])
  end

  test "a relaunched root always runs headless" do
    assert Polianka.Adopt.headless(["node", "polianka-jcode", "jcode"]) == ["node", "polianka-jcode", "jcode", "--headless"]
    assert Polianka.Adopt.headless(["node", "polianka-jcode", "jcode", "--headless"]) == ["node", "polianka-jcode", "jcode", "--headless"]
  end

  test "a rollback relaunch marks its root so the TS launcher never waits on its own switch" do
    env = Polianka.Adopt.relaunch_env(%{"HOME" => "/h"})
    assert env["POLIANKA_ADOPT_RELAUNCH"] == "1" and env["HOME"] == "/h"
    assert Polianka.Adopt.relaunch_env(nil)["POLIANKA_ADOPT_RELAUNCH"] == "1"
  end
  @tag :tmp_dir
  test "a live interactive root's step-aside marker is read, a dead one ignored", %{tmp_dir: dir} do
    f = Path.join(dir, "root-aside.json")
    File.write!(f, JSON.encode!(%{"pid" => String.to_integer(System.pid()), "mode" => "root"}))
    assert %{"mode" => "root"} = Polianka.Adopt.aside(%{home: dir})
    File.write!(f, JSON.encode!(%{"pid" => 999_999_999, "mode" => "aside"}))
    assert Polianka.Adopt.aside(%{home: dir}) == nil
    File.rm!(f)
    assert Polianka.Adopt.aside(%{home: dir}) == nil
  end

  test "an answer left undelivered for days does not hold the switch; a recent one does" do
    row = %{"status" => "idle"}
    old = %{"id" => "a1", "session" => "s1", "status" => "answered", "answered_at" => "2026-11-18T16:24:59Z"}
    fresh = %{old | "answered_at" => DateTime.utc_now() |> DateTime.to_iso8601()}
    assert Polianka.Adopt.TsTopic.reasons(row, nil, [old], [], "s1") == []
    assert :ask in Polianka.Adopt.TsTopic.reasons(row, nil, [fresh], [], "s1")
  end
end
