defmodule Polianka.Pi.ControlsTest do
  @moduledoc """
  pi session controls through the Node host (fake backend): compaction hold (G50/B48),
  set_model / thinking / compact / stats / models (G53), clear_queue / send_now (G52).
  """
  use ExUnit.Case, async: true

  alias Polianka.Pi
  alias Polianka.Pi.Conn

  @host Path.expand("../../pi-adapter/host.mjs", __DIR__)

  setup do
    n = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "pc#{n}_#{System.pid()}")
    File.mkdir_p!(dir)
    sock = Path.join(dir, "e.sock")
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :sessions)

    start_supervised!(
      {Polianka.Local, path: sock, name: Module.concat(__MODULE__, "L#{n}"), router: {Pi, :route_hello, []}}
    )

    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, sock: sock, sup: sup, id: "pi_c#{n}"}
  end

  defp start(c, env \\ []) do
    node = System.find_executable("node") || flunk("node not on PATH")

    launch = %{
      cmd: node,
      args: [@host, "--backend", "fake", "--session-dir", Path.join(c.dir, "s")],
      sock: c.sock,
      env: env
    }

    {:ok, id} = Pi.start_topic(id: c.id, topic: "t", home: c.dir, sup: c.sup, launch: launch, tools: [])
    :ok = Conn.subscribe(id)
    assert_receive {:pi_event, ^id, %{"type" => "host_ready"}}, 10_000
    id
  end

  defp user_texts(id) do
    {:ok, %{"entries" => es}} = Conn.command(id, %{"type" => "get_entries", "limit" => 500})
    for %{"message" => %{"role" => "user", "content" => t}} <- es, do: t
  end

  defp wait_until(fun, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms
    Stream.repeatedly(fn -> fun.() end)
    |> Enum.find(fn v -> v || System.monotonic_time(:millisecond) > deadline || (Process.sleep(10) && false) end)
  end

  test "prompts and steers sent while pi compacts are held and run after it ends", c do
    id = start(c, [{"FAKE_PI_COMPACT_MS", "1500"}])
    assert {:ok, %{"started" => true}} = Conn.compact(id, "keep it short")
    assert_receive {:pi_event, ^id, %{"type" => "compaction_start"}}, 5_000
    assert %{status: :compacting} = Conn.info(id)
    assert {:ok, %{"isCompacting" => true}} = Conn.get_state(id)

    assert {:ok, %{"disposition" => "queued", "held" => true}} = Conn.send_message(id, "first")
    assert {:ok, %{"disposition" => "queued", "held" => true}} =
             Conn.command(id, %{"type" => "steer", "message" => "second"})
    assert {:ok, %{"heldMessageCount" => 2}} = Conn.get_state(id)

    assert_receive {:pi_event, ^id, %{"type" => "compaction_end"}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: first"}}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: second"}}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "agent_settled"}}, 5_000
    assert user_texts(id) == ["first", "second"]
  end

  test "deliver while compacting is held, not lost", c do
    id = start(c, [{"FAKE_PI_COMPACT_MS", "1500"}])
    {:ok, %{"started" => true}} = Conn.compact(id)
    assert_receive {:pi_event, ^id, %{"type" => "compaction_start"}}, 5_000
    Conn.deliver(id, "polianka.wake", "wake up")
    assert wait_until(fn -> match?({:ok, %{"heldMessageCount" => 1}}, Conn.get_state(id)) end)
    assert_receive {:pi_event, ^id, %{"type" => "delivered"}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: [polianka.wake] wake up"}}}, 5_000
  end

  test "B48: a prompt pi refuses up front is reported as an error, not handled", c do
    id = start(c, [{"FAKE_PI_REFUSE", "No model selected"}])
    assert {:error, err} = Conn.send_message(id, "hello")
    assert inspect(err) =~ "No model selected"
  end

  test "set_model, thinking, models, stats", c do
    id = start(c)
    assert {:ok, %{"models" => ms, "current" => %{"id" => "echo"}}} = Conn.models(id)
    assert Enum.any?(ms, &(&1["id"] == "echo-2"))
    assert {:ok, %{"model" => "fake/echo-2", "level" => "high"}} = Conn.set_model(id, "fake", "echo-2", "high")
    assert {:ok, %{"model" => %{"id" => "echo-2"}, "thinkingLevel" => "high"}} = Conn.get_state(id)
    assert {:ok, %{"level" => "low"}} = Conn.set_thinking_level(id, "low")
    assert {:error, "unknown model fake/nope"} = Conn.set_model(id, "fake", "nope")

    {:ok, _} = Conn.send_message(id, "hi")
    assert_receive {:pi_event, ^id, %{"type" => "agent_settled"}}, 5_000
    assert {:ok, %{"userMessages" => 1, "assistantMessages" => 1, "contextUsage" => %{}}} = Conn.stats(id)
  end

  test "set_model while detached is queued and applied on attach", c do
    {:ok, id} = Pi.start_topic(id: c.id, topic: "t", home: c.dir, sup: c.sup, tools: [])
    assert {:ok, %{"disposition" => "queued"}} = Conn.set_model(id, "fake", "echo-2")
    assert {:error, :detached} = Conn.stats(id)
    :ok = Conn.stop(id)
    id = start(c)
    assert wait_until(fn -> match?({:ok, %{"model" => %{"id" => "echo-2"}}}, Conn.get_state(id)) end)
    assert %{queued: 0} = Conn.info(id)
  end

  test "clear_queue returns what was queued behind the running turn", c do
    id = start(c, [{"FAKE_PI_DELAY_MS", "1500"}])
    {:ok, %{"disposition" => "handled"}} = Conn.send_message(id, "long")
    assert_receive {:pi_event, ^id, %{"type" => "agent_start"}}, 5_000
    {:ok, %{"disposition" => "queued"}} = Conn.command(id, %{"type" => "follow_up", "message" => "later"})
    {:ok, %{"disposition" => "queued"}} = Conn.command(id, %{"type" => "steer", "message" => "now"})
    assert {:ok, %{"steering" => ["now"], "followUp" => ["later"]}} = Conn.clear_queue(id)
    assert_receive {:pi_event, ^id, %{"type" => "agent_settled"}}, 5_000
    assert user_texts(id) == ["long"]
  end

  test "send_now aborts the step and runs the queued messages at once", c do
    id = start(c, [{"FAKE_PI_DELAY_MS", "600"}])
    assert {:ok, %{"sent" => false}} = Conn.send_now(id)
    {:ok, _} = Conn.send_message(id, "long")
    assert_receive {:pi_event, ^id, %{"type" => "agent_start"}}, 5_000
    {:ok, %{"disposition" => "queued"}} = Conn.command(id, %{"type" => "follow_up", "message" => "urgent"})
    assert {:ok, %{"sent" => true, "count" => 1}} = Conn.send_now(id)
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: urgent"}}}, 5_000
    assert user_texts(id) == ["long", "urgent"]
    refute Enum.any?(elem(Conn.command(id, %{"type" => "get_entries"}), 1)["entries"], &(&1["message"]["content"] == "echo: long"))
  end
end
