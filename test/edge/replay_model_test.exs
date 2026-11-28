defmodule Polianka.Edge.ReplayModelTest do
  # a reattached session whose stored model is unknown learns the real one from jcode (get_runtime_info) and stores it;
  # its effort is replayed from the stored level and jcode's own effort is never stored
  use ExUnit.Case, async: false
  alias Polianka.Edge.Node.Env
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Mirror, Models}

  defmodule FakeSession do
    @moduledoc false
    def request(id, body), do: note({:request, id, body}, :ok)
    def info(_id), do: %{status: :idle, model: :persistent_term.get({__MODULE__, :live})}

    def call(id, body, _timeout), do: note({:call, id, body}, :persistent_term.get({__MODULE__, :reply}))

    defp note(m, reply) do
      send(:persistent_term.get({__MODULE__, :test}), {:fake, m})
      reply
    end
  end

  setup do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    root = Path.join(System.tmp_dir!(), "pe-replay-model-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    me = self()
    :persistent_term.put({FakeSession, :test}, me)
    :persistent_term.put({FakeSession, :live}, nil)

    opts = [
      name: :replay_model_test_rt,
      root: root,
      edge: "e1",
      start: fn _ -> {:ok, self()} end,
      stop: fn _ -> :ok end,
      session: FakeSession,
      publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end
    ]

    start_supervised!({Runtime, opts}, id: opts[:name])
    Polianka.TestLease.hold(opts[:name], ["t1"])
    {:ok, rt: opts[:name]}
  end

  defp row(rt, extra) do
    st = Env.base_st(rt)
    s = Map.merge(%{"id" => "r1", "topic" => "t1", "status" => "ready", "name" => "w"}, extra)
    Runtime.put(st, s)
    {st, s}
  end

  defp runtime_info(model, provider),
    do: {:ok, %{"model" => model, "provider" => provider, "reasoning_effort" => "low"}}

  test "unknown stored model: jcode is asked, the model is stored, the stored effort is sent", c do
    :persistent_term.put({FakeSession, :reply}, runtime_info("claude-sonnet-5-5", "anthropic"))
    {st, s} = row(c.rt, %{"model" => "unknown", "thinking" => "off"})

    Models.replay_effort(st, s, false)

    assert_receive {:fake, {:call, "r1", %{req: "get_runtime_info"}}}
    assert_receive {:fake, {:request, "r1", %{req: "set_reasoning_effort", effort: "none"}}}
    stored = Mirror.row(st, "r1")
    assert stored["model"] =~ "claude-sonnet-5-5"
    # jcode's own effort (low) is never stored, the stored level stays as it was
    assert stored["thinking"] == "off"
    assert_receive {:pub, "r1", "t1", %{"type" => "session.status", "payload" => %{"model" => model}}}
    assert model =~ "claude-sonnet-5-5"
  end

  test "unknown stored model and jcode does not know its model either: nothing is sent or stored", c do
    :persistent_term.put({FakeSession, :reply}, {:ok, %{"model" => nil, "routes" => []}})
    {st, s} = row(c.rt, %{"model" => "unknown", "thinking" => "off"})

    Models.replay_effort(st, s, false)

    assert_receive {:fake, {:call, "r1", %{req: "get_runtime_info"}}}
    refute_receive {:fake, {:request, _, _}}, 50
    assert Mirror.row(st, "r1")["model"] == "unknown"
    refute_receive {:pub, _, _, %{"payload" => %{"model" => _}}}, 50
  end

  test "known stored model: jcode is not asked, a live report never overwrites it", c do
    :persistent_term.put({FakeSession, :reply}, runtime_info("claude-opus-5-5", "anthropic"))
    :persistent_term.put({FakeSession, :live}, "claude-opus-5-5")
    {st, s} = row(c.rt, %{"model" => "anthropic/claude-sonnet-5-5", "thinking" => "high"})

    Models.replay_effort(st, s, false)

    refute_receive {:fake, {:call, _, _}}, 50
    assert_receive {:fake, {:request, "r1", %{req: "set_reasoning_effort", effort: "high"}}}
    assert Mirror.row(st, "r1")["model"] == "anthropic/claude-sonnet-5-5"
  end

  test "no stored effort: jcode's reported effort is adopted once and stored", c do
    :persistent_term.put({FakeSession, :reply}, {:ok, %{"model" => "claude-sonnet-5-5", "reasoning_effort" => "high"}})
    {st, s} = row(c.rt, %{"model" => "anthropic/claude-sonnet-5-5"})

    Models.replay_effort(st, s, false)

    assert_receive {:fake, {:call, "r1", %{req: "get_runtime_info"}}}
    assert_receive {:fake, {:request, "r1", %{req: "set_reasoning_effort", effort: "high"}}}
    assert Mirror.row(st, "r1")["thinking"] == "high"
    assert_receive {:pub, "r1", "t1", %{"type" => "session.status", "payload" => %{"thinking" => "high"}}}
  end

  test "no stored effort and jcode reports none: stored as off", c do
    :persistent_term.put({FakeSession, :reply}, {:ok, %{"model" => "claude-sonnet-5-5", "reasoning_effort" => "none"}})
    {st, s} = row(c.rt, %{"model" => "anthropic/claude-sonnet-5-5", "thinking" => ""})

    Models.replay_effort(st, s, false)

    assert Mirror.row(st, "r1")["thinking"] == "off"
    assert_receive {:fake, {:request, "r1", %{req: "set_reasoning_effort", effort: "none"}}}
  end

  test "no stored effort and jcode reports nothing: the planned level applies", c do
    :persistent_term.put({FakeSession, :reply}, {:ok, %{"model" => nil}})
    {st, s} = row(c.rt, %{"model" => "anthropic/claude-sonnet-5-5"})

    Models.replay_effort(st, s, false)

    # nothing to adopt: the config default for the family is stored and sent, as before
    assert Mirror.row(st, "r1")["thinking"] == "high"
    assert_receive {:fake, {:request, "r1", %{req: "set_reasoning_effort", effort: "high"}}}
  end

  test "a stored effort is never replaced by a report", c do
    :persistent_term.put({FakeSession, :reply}, {:ok, %{"model" => "claude-sonnet-5-5", "reasoning_effort" => "low"}})
    {st, s} = row(c.rt, %{"model" => "anthropic/claude-sonnet-5-5", "thinking" => "max"})

    Models.replay_effort(st, s, false)

    refute_receive {:fake, {:call, _, _}}, 50
    assert Mirror.row(st, "r1")["thinking"] == "max"
    assert_receive {:fake, {:request, "r1", %{req: "set_reasoning_effort", effort: "max"}}}
  end
end
