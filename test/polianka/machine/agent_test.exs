defmodule Polianka.Machine.AgentTest do
  use ExUnit.Case, async: false

  alias Polianka.Machine.{Agent, FakeSteps}
  alias Polianka.Records.{ReconcilerKit, Store, Switch}

  setup do
    prev = System.get_env("POLIANKA_ROLE")
    on_exit(fn -> if prev, do: System.put_env("POLIANKA_ROLE", prev), else: System.delete_env("POLIANKA_ROLE") end)
    System.delete_env("POLIANKA_ROLE")
    on_exit(fn -> :persistent_term.erase({Polianka.Broker.Grants, :records_store}) end)
    :ok
  end

  test "the agent opens its own store under var/machine/<host> and runs the release reconciler" do
    root = Path.join(System.tmp_dir!(), "agent_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    steps = FakeSteps.new(%{current: "v1", running: "v1"})

    sup =
      start_supervised!(
        {Agent,
         name: :agent_t,
         host: "h1",
         root: root,
         store_name: :agent_t_store,
         daemon: :agent_t_daemon,
         runners: :agent_t_runners,
         steps: FakeSteps,
         state: [fake: steps]}
      )

    assert Process.alive?(sup)
    assert File.exists?(Agent.store_path(root, "h1"))
    assert Agent.store() == :agent_t_store
    # topic access reads grant records from this store at call time
    assert Polianka.Broker.Grants.records_store() == :agent_t_store
    store = :agent_t_store
    Switch.set(store, "lili", "release", "h1", "new")
    {:ok, _} = Store.want(store, "hub", "release", "h1", owner: "machine:h1", data: %{"version" => "v1"})
    assert ReconcilerKit.await_seen(store, "release", "h1", 1, 15_000).state == "ok"
  end

  test "in a topic sandbox the agent does not start (release actions never run there)" do
    System.put_env("POLIANKA_ROLE", "topic")
    refute Agent.enabled?()
    assert Agent.init([]) == :ignore
  end
end
