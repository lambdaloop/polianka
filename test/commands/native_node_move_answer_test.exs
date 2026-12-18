defmodule Polianka.Commands.NativeNodeMoveAnswerTest do
  # Lili's Allow on a folder move card, answered on the web while the topic is served by its topic node: the answer
  # carries the card's record (op topic_move, target folder, plan hash) through the node's own runtime, and the
  # runtime's move handler runs that move with that hash. Before, the node sent it to an edge link core that does not
  # run there (`noproc` on every try), so the move never happened.
  # global app env (:roles, :test_node_apply): not async
  use ExUnit.Case, async: false

  alias Polianka.Commands.Native
  alias Polianka.Edge.Runtime
  alias Polianka.Topic.NativeAnswer

  defmodule Host do
    @moduledoc false
    def send_message(_id, _text), do: :ok
    def info(_id), do: %{status: :idle}
    def request(_id, _body), do: {:ok, %{}}
    def call(_id, _body, _t), do: {:ok, %{}}
  end

  @access %{
    "op" => "topic_move",
    "session" => "m1",
    "topic" => "t1",
    "to" => "/x/pi/polianka-elixir",
    "dir" => "/x/pi/polianka-elixir",
    "hash" => "46de3f65ad1a14d7",
    "route" => "lili"
  }

  # the asks row as the node stores it; only the card record goes with the answer (never the client's args)
  @ask %{
    "id" => "a_mv_1",
    "session" => "m1",
    "node" => "m1",
    "topic" => "t1",
    "irreversible_class" => "access",
    "access" => @access,
    "takeaway" => "Move the folder of polianka into .../polianka-elixir?",
    "status" => "open"
  }

  setup do
    me = self()
    Application.put_env(:polianka, :roles, ["topic"])

    Application.put_env(:polianka, :test_node_apply, fn cmd ->
      send(me, {:applied, cmd})
      %{"accepted" => true}
    end)

    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    root = Path.join(System.tmp_dir!(), "pe-move-answer-#{System.unique_integer([:positive])}")
    Application.put_env(:polianka, :user_jcode_home, "/nonexistent/pe-test-jcode-home")

    on_exit(fn ->
      File.rm_rf(root)
      Application.delete_env(:polianka, :roles)
      Application.delete_env(:polianka, :test_node_apply)
    end)

    {:ok, root: root, me: me}
  end

  defp frame(option, actor, via) do
    %{
      "op" => "answer_ask",
      "node" => "m1",
      "topic" => "t1",
      "actor" => actor,
      "via" => via,
      "args" => %{"ask" => @ask["id"], "option" => option, "ask_record" => NativeAnswer.ask_record(@ask)}
    }
  end

  defp runtime(c, mover) do
    me = c.me
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"rt_move#{System.unique_integer([:positive])}"

    opts = [
      name: name,
      root: c.root,
      edge: "e1",
      start: fn o ->
        send(me, {:start, o})
        {:ok, self()}
      end,
      stop: fn id ->
        send(me, {:stop, id})
        :ok
      end,
      launch_attempts: 1,
      session: Host,
      publish: fn _sid, _topic, _ev -> :ok end,
      topic_move: mover
    ]

    start_supervised!({Runtime, opts}, id: name)
    Polianka.TestLease.hold(name, ["t1"])
    name
  end

  test "Lili's Allow on a move card goes to the node's own runtime with the card's folder and plan hash, and runs that move",
       c do
    assert {:ok, %{"accepted" => true}} = Native.command("edge-a", "c_mv", frame("allow", "human", "web"))
    assert_received {:applied, %{"op" => "answer_ask", "actor" => "human", "args" => args}}
    assert args["option"] == "allow"
    rec = args["ask_record"]
    assert rec["irreversible_class"] == "access"
    assert rec["access"] == @access

    # what the topic root hands the runtime's access handler for this answer
    me = self()

    mover = fn tid, to, hash, opts ->
      send(me, {:moved, tid, to, hash, opts[:actor]})
      {:ok, %{"to" => to}}
    end

    rt = runtime(c, mover)
    Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
    assert_receive {:start, _}, 5_000

    Runtime.edge_send(
      rt,
      "t1",
      {:root_handler, :access, rec, %{"option" => "allow", "actor" => "human", "via" => "web"}}
    )

    assert_receive {:moved, "t1", "/x/pi/polianka-elixir", "46de3f65ad1a14d7", "human"}, 5_000
  end

  test "a Deny on a move card also reaches the node's runtime, and moves nothing", c do
    assert {:ok, _} = Native.command("edge-a", "c_mv2", frame("deny", "human", "web"))
    assert_received {:applied, %{"args" => %{"option" => "deny", "ask_record" => rec}}}

    me = self()

    mover = fn tid, to, hash, _ ->
      send(me, {:moved, tid, to, hash})
      {:ok, %{}}
    end

    rt = runtime(c, mover)
    Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
    assert_receive {:start, _}, 5_000

    Runtime.edge_send(
      rt,
      "t1",
      {:root_handler, :access, rec, %{"option" => "deny", "actor" => "human", "via" => "web"}}
    )

    refute_receive {:moved, _, _, _}, 300
  end
end
