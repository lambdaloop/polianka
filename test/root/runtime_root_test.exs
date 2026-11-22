defmodule Polianka.Root.RuntimeRootTest do
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Prompts

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text), do: note({:send_message, id, text})
    def answer(_id, _text), do: {:error, :no_question}
    def request(id, body), do: note({:request, id, body})
    def resume(id), do: note({:resume, id})
    def info(_id), do: %{status: :idle}
    defp note(m), do: (send(:persistent_term.get({__MODULE__, :test}), {:fake, m}); :ok)
  end

  @prompts Path.expand("fixtures/prompts", __DIR__)

  setup do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}], Process.whereis(name) == nil,
        do: start_supervised!(spec)
    root = Path.join(System.tmp_dir!(), "pe-rootrt-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    me = self()
    :persistent_term.put({FakeSession, :test}, me)
    name = :"rt#{System.unique_integer([:positive])}"
    opts = [name: name, root: root, edge: "e1", prompts_dir: @prompts,
            start: fn o -> send(me, {:start, o}); {:ok, self()} end,
            stop: fn _ -> :ok end, session: FakeSession, publish: fn _, _, _ -> :ok end,
            root_opts: [sweep_ms: 3_600_000]]
    start_supervised!({Runtime, opts}, id: name)
    {:ok, rt: name}
  end

  test "manager and child sessions start with the composed root prompt", %{rt: rt} do
    Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
    assert_receive {:start, o}, 2_000
    root = Runtime.root(rt, "t1")
    assert is_pid(root)
    {:ok, want, _} = Prompts.compose(Polianka.Root.Server.root_view(root, []), "m1", prompts_dir: @prompts)
    assert o[:policy][:system_prompt_append] == want
    assert want =~ "## Ledger card" and want =~ "Lili is"

    Runtime.handle(rt, %{"op" => "spawn", "session" => "c1", "topic" => "t1", "role" => "worker", "name" => "alpha",
                         "spawn" => %{"task" => "do it", "done_when" => "done", "mode" => "build"}})
    assert_receive {:start, oc}, 2_000
    child_prompt = oc[:policy][:system_prompt_append]
    assert child_prompt != o[:policy][:system_prompt_append]
    assert child_prompt =~ "alpha" and child_prompt =~ "session alpha of topic t1"
  end
end
