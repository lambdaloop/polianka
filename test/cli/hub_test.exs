defmodule Polianka.CLI.HubTest do
  use ExUnit.Case, async: true
  alias Polianka.CLI
  alias Polianka.CLI.Hub

  defmodule Api do
    def roots,
      do: [
        %{"topic" => "t1", "topic_name" => "alpha", "folder" => "/w/a", "session" => "m1"},
        %{"topic" => "t2", "folder" => "/w/b", "session" => "m2"}
      ]

    def sessions,
      do: [
        %{"id" => "m1", "name" => "manager", "topic" => "t1", "role" => "manager", "status" => "working"},
        %{"id" => "s2", "name" => "worker", "topic" => "t1", "status" => "idle"},
        %{"id" => "s9", "name" => "stranger", "topic" => "t2", "status" => "working"}
      ]

    def rows("t1", "asks"),
      do:
        {:ok,
         [
           %{
             "id" => "a1",
             "node" => "s2",
             "session" => "s2",
             "status" => "open",
             "takeaway" => "pick",
             "blocking" => true,
             "options" => [%{"id" => "yes", "label" => "Yes"}]
           }
         ]}

    def rows(_, _), do: {:ok, []}

    def cmd(c),
      do:
        (
          send(self(), {:cmd, c})
          %{"accepted" => true}
        )

    def query(_t, "inbox", _), do: {:ok, []}
  end

  defp run(argv, cwd \\ "/w/a/sub"), do: Hub.run(argv, cwd, Api)

  test "root picking by cwd and --topic, exit codes" do
    assert {:print, "t1 · 2 sessions · 1 open asks" <> _} = run(["status"])
    assert {:print, "t2" <> _} = run(["status", "--topic", "t2"])
    assert {:error, "pi-hub: several live roots" <> _, 2} = run(["status"], "/elsewhere")
    assert {:error, _, 3} = run(["status", "--topic", "nope"])
    assert {:error, _, 2} = run(["bogus"])
  end

  test "ls and asks" do
    assert {:print, ls} = run(["ls"])
    assert ls =~ "t1" and ls =~ "t2"
    assert {:print, asks} = run(["asks"])
    assert asks =~ "a1" and asks =~ "blocking"
  end

  test "answer, withdraw, send, abort, pause dispatch runtime commands" do
    assert {:print, "answered a1"} = run(["answer", "1", "yes"])
    assert_received {:cmd, %{"op" => "answer_ask", "session" => "s2", "args" => %{"ask" => "a1", "option" => "yes"}}}
    assert {:print, "withdrawn a1"} = run(["withdraw", "a1"])
    assert_received {:cmd, %{"op" => "answer_ask", "args" => %{"withdraw" => true}}}
    assert {:error, "pi-hub: no ask zz", _} = run(["answer", "zz", "yes"])
    assert {:print, "sent"} = run(["send", "worker", "hi", "there", "--steer"])
    assert_received {:cmd, %{"op" => "rpc", "session" => "s2", "rpc" => %{"type" => "steer", "message" => "hi there"}}}
    assert {:print, "aborted"} = run(["abort", "worker"])
    assert {:print, _} = run(["pause", "worker"])
    assert_received {:cmd, %{"op" => "pause", "args" => %{"node" => "s2"}}}
    assert {:print, _} = run(["away"])
    assert_received {:cmd, %{"op" => "presence", "args" => %{"state" => "away"}}}
  end

  test "a session of another topic cannot be reached by id or by name" do
    assert {:error, "pi-hub: no session s9", 4} = run(["send", "s9", "hi"])
    assert {:error, "pi-hub: no session stranger", 4} = run(["kill", "stranger"])
    assert {:error, "pi-hub: no session stranger", 4} = run(["abort", "stranger"])
    refute_received {:cmd, _}
    # with its own topic chosen it resolves
    assert {:print, "aborted"} = run(["abort", "stranger", "--topic", "t2"])
    assert_received {:cmd, %{"op" => "rpc", "session" => "s9"}}
  end

  test "polianka hub routes to Hub" do
    assert {:error, _, 2} = CLI.run(["hub", "bogus"], nil, "/")
  end
end
