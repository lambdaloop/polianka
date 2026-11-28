defmodule Polianka.Verify.RuntimeRowsTest do
  # verify lane: probes parity rows against Edge.Runtime ops (R17 R20 R21 R42-R46 R49 R53)
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text), do: note({:send_message, id, text})

    def answer(id, text),
      do:
        (
          note({:answer, id, text})
          Process.get(:answer_reply, {:error, :no_question})
        )

    def request(id, body), do: note({:request, id, body})
    def resume(id), do: note({:resume, id})

    def info(id),
      do:
        (
          note({:info, id})
          %{status: :persistent_term.get({__MODULE__, :status}, :working)}
        )

    defp note(m),
      do:
        (
          send(:persistent_term.get({__MODULE__, :test}), {:fake, m})
          :ok
        )
  end

  setup do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    root = Path.join(System.tmp_dir!(), "pe-runtime-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    me = self()
    :persistent_term.put({FakeSession, :test}, me)

    opts = [
      name: :"rt#{System.unique_integer([:positive])}",
      root: root,
      edge: "e1",
      start: fn o ->
        send(me, {:start, o})
        {:ok, self()}
      end,
      stop: fn id ->
        send(me, {:stop, id})
        :ok
      end,
      session: FakeSession,
      publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end
    ]

    {:ok, root: root, opts: opts}
  end

  defp start(c, extra \\ []) do
    opts = Keyword.merge(c.opts, extra)
    pid = start_supervised!({Runtime, opts}, id: opts[:name])
    Polianka.TestLease.hold(opts[:name], ["t1"])
    {pid, opts[:name]}
  end

  defp spawn_cmd(sid, extra \\ %{}),
    do:
      Map.merge(
        %{
          "op" => "spawn",
          "session" => sid,
          "topic" => "t1",
          "role" => "worker",
          "name" => "w",
          "spawn" => %{"task" => "do it", "done_when" => "done"}
        },
        extra
      )

  defp unknown?(r),
    do:
      match?(%{"error" => "unknown op" <> _}, r) or
        (is_map(r) and inspect(r) =~ "unknown op" and not (inspect(r) =~ "unknown op nil"))

  test "R17: pause publishes session.paused", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("p1"))
    assert_receive {:start, _}
    assert %{"accepted" => true} = Runtime.handle(rt, %{"op" => "pause", "session" => "p1"})
    assert_receive {:pub, "p1", "t1", %{"type" => "session.paused"}}
  end

  test "R17: pause emits control.applied", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("p1"))
    Runtime.handle(rt, %{"op" => "pause", "session" => "p1"})
    assert_receive {:pub, _, "t1", %{"type" => "control.applied"}}
  end

  test "R20: set_mode (legacy preset name) publishes the settings changes", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("o1"))
    assert_receive {:fake, {:send_message, "o1", _}}

    Runtime.handle(rt, %{"op" => "set_mode", "session" => "o1", "confirm_widen" => true, "args" => %{"mode" => "build"}})

    assert_receive {:pub, "o1", "t1", %{"type" => "session.settings_changed"}}
  end

  test "R20: set_mode tells the agent", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("o1"))
    assert_receive {:fake, {:send_message, "o1", _}}

    Runtime.handle(rt, %{"op" => "set_mode", "session" => "o1", "confirm_widen" => true, "args" => %{"mode" => "build"}})

    assert_receive {:fake, {:send_message, "o1", text}}
    assert text =~ "polianka.settings"
  end

  test "B28: watch_ctl is a known op (no watches -> explicit error)", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("x1"))

    r =
      Runtime.handle(rt, %{
        "op" => "watch_ctl",
        "session" => "x1",
        "topic" => "nope-topic",
        "args" => %{"op" => "check_now", "watch" => "w"}
      })

    refute unknown?(r)
    assert inspect(r) =~ "watch_ctl"
  end

  test "G45/C28: request_review spawns a reviewer; its report settles into result.reviewed, a post, a root note and a kill",
       c do
    res = %{"id" => "r_abcd", "node" => "m1", "claim" => "acc is 0.9", "status" => "proposed", "review_requests" => []}

    {_, rt} =
      start(c,
        repo: c.root,
        review_models: ["openai/gpt-5", "anthropic/claude"],
        topic_rows: fn "t1", "results" -> [res] end
      )

    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => "m1",
      "topic" => "t1",
      "role" => "manager",
      "name" => "mgr",
      "model" => "anthropic/claude"
    })

    assert %{"error" => "unknown_result"} =
             Runtime.handle(rt, %{"op" => "request_review", "topic" => "t1", "args" => %{"result" => "nope"}})

    assert %{"accepted" => true, "session" => rv, "model" => "openai/gpt-5", "same_vendor" => false} =
             Runtime.handle(rt, %{
               "op" => "request_review",
               "id" => "c1",
               "topic" => "t1",
               "args" => %{"result" => "r_abcd"}
             })

    assert_receive {:pub, "m1", "t1",
                    %{
                      "type" => "result.updated",
                      "payload" => %{"patch" => %{"review_requests" => [%{"state" => "running", "reviewer" => ^rv}]}}
                    }}

    assert_receive {:fake, {:send_message, ^rv, card}}
    assert card =~ "REVIEWER"
    name = Runtime.sessions(rt)[rv]["name"]
    # no report yet: one nudge
    Polianka.Edge.Router.cast(rt, {:sid, rv}, {:review_settled, rv, "done"})
    assert_receive {:fake, {:send_message, ^rv, nudge}}
    assert nudge =~ "report.json"
    File.mkdir_p!(Path.join([c.root, "dev", "sessions", name]))

    File.write!(
      Path.join([c.root, "dev", "sessions", name, "report.json"]),
      JSON.encode!(%{
        "result" => "r_abcd",
        "verdict" => "pass",
        "items" => [],
        "summary" => "holds",
        "reproduced" => "yes"
      })
    )

    Polianka.Edge.Runtime.root_after_turn(rt, rv, %{"outcome" => "done"})

    assert_receive {:pub, "m1", "t1",
                    %{"type" => "result.reviewed", "payload" => %{"review" => %{"verdict" => "pass"}}}}

    assert_receive {:pub, ^rv, "t1", %{"type" => "post.created"}}
    assert_receive {:fake, {:send_message, "m1", text}}
    assert text =~ "verdict on r_abcd: pass"
    assert_receive {:stop, ^rv}
  end

  # ported ops: the runtime routes them (validation errors, not unknown op)
  for {row, op} <- [
        {"R42", "edit_doc"},
        {"R44", "revert_commit"},
        {"R44", "request_review"},
        {"R45", "watch_ctl"},
        {"R45", "intent_resolve"},
        {"R49", "transcript_pull"},
        {"R49", "subagent_pull"}
      ] do
    test "#{row}: op #{op} is routed", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("x1"))
      refute unknown?(Runtime.handle(rt, %{"op" => unquote(op), "session" => "x1", "topic" => "t1", "args" => %{}}))
    end
  end
end
