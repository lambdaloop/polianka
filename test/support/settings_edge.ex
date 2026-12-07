defmodule Polianka.Test.SettingsEdge do
  @moduledoc """
  Records lane B tests on a real topic edge: `Polianka.Edge.Runtime` (TopicEdge, the real command, rpc, connect and
  hold paths) with a scripted jcode harness behind the session module, the records store and the settings runner.
  Call `start/0` from a test's setup.
  """
  import ExUnit.Callbacks, only: [start_supervised!: 1, start_supervised!: 2, on_exit: 1]
  import ExUnit.Assertions, only: [flunk: 1]

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{HostDeps, Mirror}
  alias Polianka.Records.{ReconcilerKit, Settings, Switch}

  @kind "session_settings"

  defmodule Harness do
    @moduledoc false
    # a jcode: runs one model and effort, answers runtime_info, takes set_model / set_reasoning_effort
    # (or refuses them while :refuse is set); every request is reported to the test
    def call(id, body, _t) do
      send(:persistent_term.get({__MODULE__, :test}), {:call, id, body})
      reply(body)
    end

    def request(id, body), do: call(id, body, 0)
    def send_message(_id, _text), do: :ok
    def note_relaunch(_id, _why), do: :ok
    def info(_), do: %{status: :idle}

    def state, do: Agent.get(agent(), & &1)
    def put(kv), do: Agent.update(agent(), &Map.merge(&1, Map.new(kv)))
    defp agent, do: :persistent_term.get({__MODULE__, :agent})

    defp reply(%{req: "get_runtime_info"}) do
      s = state()

      {:ok,
       %{
         "ev" => "runtime_info",
         "provider" => "claude",
         "model" => s.model,
         "reasoning_effort" => s.effort,
         "routes" => for(m <- ~w(claude-opus-4-7 claude-sonnet-5-5 claude-haiku-5-5), do: route(m))
       }}
    end

    defp reply(%{req: "list_models"}),
      do: {:ok, %{"ev" => "models", "models" => ~w(claude-opus-4-7 claude-sonnet-5-5 claude-haiku-5-5)}}

    defp reply(%{req: r} = b) when r in ["set_model", "set_reasoning_effort"] do
      if state().refuse do
        {:error, "invalid_request: refused"}
      else
        send(:persistent_term.get({__MODULE__, :test}), {:sent, b})

        case b do
          %{model: m} -> put(model: m |> String.split(":") |> List.last())
          %{effort: e} -> put(effort: e)
        end

        {:ok, %{"ev" => "ok"}}
      end
    end

    defp reply(_), do: {:ok, %{"ev" => "ok"}}

    defp route(m), do: %{"provider" => "Claude", "model" => m, "available" => true}
  end

  @doc "A runtime named uniquely with session s1 spawned in topic t1 (stopped), its own store. `%{rt:, store:}`."
  def start do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    me = self()
    root = Path.join(System.tmp_dir!(), "pe-recb-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    Application.put_env(:polianka, :user_jcode_home, "/nonexistent/pe-test-jcode-home")

    {:ok, agent} = Agent.start_link(fn -> %{model: "claude-haiku-5-5", effort: "low", refuse: false} end)
    :persistent_term.put({Harness, :agent}, agent)
    :persistent_term.put({Harness, :test}, me)

    store = ReconcilerKit.start_store(:event_store)
    # one atom per test runtime, test-only
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"recb#{System.unique_integer([:positive])}"
    Application.put_env(:polianka, Settings, store: store, edge: name, mode_ttl_ms: 0)
    on_exit(fn -> Application.delete_env(:polianka, Settings) end)

    opts = [
      name: name,
      root: root,
      edge: "e1",
      start: fn o ->
        send(me, {:start, o})
        {:ok, self()}
      end,
      stop: fn _ -> :ok end,
      launch_attempts: 1,
      session: Harness,
      publish: fn _sid, _topic, _ev -> :ok end
    ]

    start_supervised!({Runtime, opts}, id: name)
    Polianka.TestLease.hold(name, ["t1"])

    Runtime.handle(name, %{
      "op" => "spawn",
      "session" => "s1",
      "topic" => "t1",
      "role" => "worker",
      "name" => "w",
      "spawn" => nil
    })

    receive do
      {:start, _} -> :ok
    after
      5_000 -> flunk("session s1 not started")
    end

    %{rt: name, store: store}
  end

  def runner(store),
    do:
      ReconcilerKit.start_runner(store,
        reconciler: Polianka.Records.Settings.Reconciler,
        state: nil,
        kinds: [@kind, "topic_settings"],
        name: Settings.runner()
      )

  def mode!(store, mode, kind \\ @kind), do: {:ok, _} = Switch.set(store, "lili", kind, "t1", mode)

  def row(sid \\ "s1") do
    {:ok, r} = Settings.in_edge("t1", fn st -> {Mirror.row(st, sid), st} end)
    r
  end

  def status!(status, model \\ "anthropic/claude-sonnet-5-5", thinking \\ "high") do
    HostDeps.adopt("s1", %{"status" => status, "model" => model, "thinking" => thinking})
    wait_until(fn -> row()["status"] == status and row()["model"] == model end)
  end

  def pick(rt, model, how \\ :op) do
    c =
      case how do
        :op ->
          %{"op" => "set_model", "node" => "s1", "provider" => "anthropic", "modelId" => model}

        :rpc ->
          %{
            "op" => "rpc",
            "session" => "s1",
            "rpc" => %{"type" => "set_model", "provider" => "anthropic", "modelId" => model}
          }
      end

    Runtime.handle(rt, c)
  end

  def wait_until(f, n \\ 200) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("condition not reached")
      true -> Process.sleep(20) && wait_until(f, n - 1)
    end
  end
end
