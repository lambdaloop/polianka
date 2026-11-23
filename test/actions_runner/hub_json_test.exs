defmodule Polianka.Actions.HubJsonTest do
  use ExUnit.Case, async: true
  alias Polianka.Actions.{HubJson, Server}

  @moduletag :tmp_dir

  defp start(dir) do
    me = self()

    deps = %{
      emit: fn t, n, p, tk -> send(me, {:ev, t, n, p, tk}) end,
      note: fn sid, text, wake -> send(me, {:note, sid, text, wake}) end,
      manager_line: fn _, _ -> :ok end,
      log: fn _ -> :ok end,
      who: fn
        "s1" -> %{name: "worker-1", mode: "build"}
        _ -> nil
      end,
      env: fn -> [] end
    }

    {:ok, pid} =
      Server.start_link(
        repo: dir,
        rt_dir: Path.join(dir, "rt"),
        dev_dir: Path.join(dir, "dev"),
        root_sid: "root",
        deps: deps
      )

    pid
  end

  setup %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, ".pi"))

    File.write!(
      Path.join(dir, ".pi/hub.json"),
      ~s({"name": "t", "actions": {"a": {"run": "echo a"}}})
    )

    :ok
  end

  test "other keys pass, an actions change becomes a diff card, approve writes it", %{
    tmp_dir: dir
  } do
    srv = start(dir)
    f = Path.join(dir, ".pi/hub.json")

    assert nil ==
             Server.hub_json_gate(
               srv,
               "s1",
               "edit",
               %{"file_path" => f, "old_string" => ~s("t"), "new_string" => ~s("u")},
               dir
             )

    assert nil ==
             Server.hub_json_gate(
               srv,
               "s1",
               "write",
               %{"file_path" => "other.json", "content" => "{}"},
               dir
             )

    inp = %{
      "file_path" => ".pi/hub.json",
      "old_string" => ~s("echo a"}),
      "new_string" => ~s("echo a"}, "b": {"run": "echo b"})
    }

    assert {:block, why} = Server.hub_json_gate(srv, "s1", "edit", inp, dir)
    assert why =~ "needs Lili's approval"
    assert_receive {:ev, "ask.created", "s1", ask, _}
    assert ask["body"] =~ "+ b"
    assert ask["action_req"]["summary"] == "edit actions: + b"
    assert :ok = Server.answer(srv, ask["id"], %{"by" => "human", "option" => "approve"})
    assert_receive {:note, "s1", text, true}
    assert text =~ "Lili approved"
    assert File.read!(f) =~ "echo b"
  end

  test "reject and a stale card write nothing; shell writes are refused", %{tmp_dir: dir} do
    srv = start(dir)
    f = Path.join(dir, ".pi/hub.json")
    w = %{"file_path" => f, "content" => ~s({"actions": {}})}
    assert {:block, _} = Server.hub_json_gate(srv, "s1", "write", w, dir)
    assert_receive {:ev, "ask.created", _, a1, _}
    assert :ok = Server.answer(srv, a1["id"], %{"by" => "human", "option" => "reject"})
    assert_receive {:note, "s1", t1, _}
    assert t1 =~ "rejected"

    assert {:block, _} = Server.hub_json_gate(srv, "s1", "write", w, dir)
    assert_receive {:ev, "ask.created", _, a2, _}
    File.write!(f, ~s({"actions": {"z": {"run": "true"}}}))
    assert :ok = Server.answer(srv, a2["id"], %{"by" => "human", "option" => "approve"})
    assert_receive {:note, "s1", t2, _}
    assert t2 =~ "changed since the card"
    assert File.read!(f) =~ "\"z\""

    assert {:block, r} =
             Server.hub_json_gate(srv, "s1", "bash", %{"command" => "echo x > .pi/hub.json"}, dir)

    assert r == HubJson.shell_reason()
    assert nil == Server.hub_json_gate(srv, "s1", "bash", %{"command" => "cat .pi/hub.json"}, dir)
  end
end
