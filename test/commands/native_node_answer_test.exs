defmodule Polianka.Commands.NativeNodeAnswerTest do
  # On a topic node (role "topic") no edge link core runs, so an answer sent through it was `noproc` on every try and
  # reached the session only when the hub sent it again. The node applies it on its own runtime instead.
  # global app env (:roles, :test_node_apply): not async
  use ExUnit.Case, async: false

  alias Polianka.Commands.Native

  @frame %{
    "op" => "answer_ask",
    "node" => "s_asker",
    "topic" => "t_node_answer",
    "args" => %{"ask" => "a_1", "option" => "yes"},
    "actor" => "human"
  }

  setup do
    me = self()
    Application.put_env(:polianka, :roles, ["topic"])

    Application.put_env(:polianka, :test_node_apply, fn cmd ->
      send(me, {:applied, cmd})
      reply()
    end)

    on_exit(fn ->
      Application.delete_env(:polianka, :roles)
      Application.delete_env(:polianka, :test_node_apply)
      Application.delete_env(:polianka, :test_node_reply)
    end)

    :ok
  end

  defp reply, do: Application.get_env(:polianka, :test_node_reply) || %{"accepted" => true}

  test "an answer on a topic node goes to its own runtime, not to a core that is not there" do
    assert {:ok, %{"accepted" => true}} = Native.command("edge-a", "c_1", @frame)
    assert_received {:applied, %{"op" => "answer_ask", "args" => %{"ask" => "a_1", "option" => "yes"}}}
  end

  test "a runtime that refuses the answer is an error with its reason" do
    Application.put_env(:polianka, :test_node_reply, %{"accepted" => false, "error" => "session s_asker is stopped"})
    assert {:error, "session s_asker is stopped"} = Native.command("edge-a", "c_2", @frame)
  end
end
