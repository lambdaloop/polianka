defmodule Polianka.Topic.CommandLogPatientSpecTest do
  # An answer to an ask is held through noproc (its session node down or relaunching) instead of dying after five
  # attempts; a non-answer command keeps the old five-attempt limit.
  use ExUnit.Case, async: false

  alias Polianka.Commands.Queue
  alias Polianka.Topic.CommandLog

  setup do
    unless Process.whereis(Polianka.Commands.QueueSup),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})

    {:ok, topic: "pat-#{System.unique_integer([:positive])}"}
  end

  defp spec_cmd(id) do
    %{
      "id" => id,
      "op" => "answer_ask",
      "node" => "s1",
      "args" => %{"ask" => "a1", "option" => "approve", "ask_record" => %{"gate" => %{"module" => "spec"}}}
    }
  end

  # an attempt that waits for the test: {:try, id, pid} then the test answers {:ans, reply}; queue options as the
  # command log sends them
  defp item(cmd) do
    me = self()
    id = cmd["id"]

    attempt = fn ->
      send(me, {:try, id, self()})

      receive do
        {:ans, r} -> r
      end
    end

    Map.merge(
      %{id: id, cmd: cmd, frame: %{"op" => "answer_ask"}, reply_to: me, send: attempt},
      CommandLog.queue_opts(cmd)
    )
  end

  defp result(id) do
    receive do
      {:"$gen_cast", {:cmd_result, nil, %{"id" => ^id} = f}} -> f
    after
      3_000 -> flunk("no result for #{id}")
    end
  end

  test "an answer to an ask carries a patient 24 h queue option; other commands do not" do
    assert %{patient: true, deadline_ms: 86_400_000, attempt_ms: 90_000, lane: {:cmd, "x"}} =
             CommandLog.queue_opts(spec_cmd("x"))

    assert %{patient: true, deadline_ms: 86_400_000} =
             CommandLog.queue_opts(%{"id" => "y", "op" => "answer_ask", "args" => %{"ask" => "a2", "option" => "yes"}})

    assert CommandLog.queue_opts(%{"id" => "z", "op" => "presence_ping", "args" => %{}}) == %{}

    notice = %{"id" => "n", "op" => "rpc", "idem_key" => "answer-undelivered:a1", "args" => %{}}
    assert %{patient: true, deadline_ms: 86_400_000} = CommandLog.queue_opts(notice)
    assert CommandLog.queue_opts(%{"id" => "w", "op" => "rpc", "args" => %{}}) == %{}
  end

  test "a spec answer that meets noproc past five attempts is retried until the edge is back, then delivered", %{
    topic: t
  } do
    Queue.submit(t, item(spec_cmd("ps1")))

    for _ <- 1..6 do
      assert_receive {:try, "ps1", p}, 3_000
      send(p, {:ans, {:error, {:down, :noproc}}})
    end

    assert_receive {:try, "ps1", p}, 3_000
    send(p, {:ans, {:ok, %{}}})
    assert result("ps1")["ok"]
  end

  test "the same noproc on a non-answer command is dead after five attempts (unchanged)", %{topic: t} do
    cmd = %{"id" => "cs1", "op" => "presence_ping", "node" => "s1", "args" => %{}}
    Queue.submit(t, item(cmd))

    for _ <- 1..5 do
      assert_receive {:try, "cs1", p}, 3_000
      send(p, {:ans, {:error, {:down, :noproc}}})
    end

    f = result("cs1")
    refute f["ok"]
    assert inspect(f) =~ "dead after 5 attempts"
  end

  test "a spec answer re-sent with its id after a restart joins the pending attempt and gets one result", %{topic: t} do
    Queue.submit(t, item(spec_cmd("rs1")))
    assert_receive {:try, "rs1", p1}, 3_000
    send(p1, {:ans, {:error, {:down, :noproc}}})

    # the node restarts: the topic hands the open command to the queue again under the same id
    Queue.submit(t, item(spec_cmd("rs1")))
    assert_receive {:try, "rs1", p2}, 3_000
    send(p2, {:ans, {:ok, %{}}})

    assert result("rs1")["ok"]
    refute_receive {:"$gen_cast", {:cmd_result, nil, %{"id" => "rs1"}}}, 200
  end
end
