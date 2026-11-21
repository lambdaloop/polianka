defmodule Polianka.SkeletonTest do
  use ExUnit.Case, async: false

  test "library mode starts registry and sessions only" do
    assert Process.whereis(Polianka.Registry)
    assert Process.whereis(Polianka.Sessions)
    refute Process.whereis(Polianka.Core.Supervisor)
  end

  test "core and edge supervisors start under the tree and health reports them" do
    Application.put_env(:polianka, PoliankaWeb.Endpoint,
      Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
        server: false, secret_key_base: String.duplicate("k", 64)))
    {:ok, _} = Supervisor.start_child(Polianka.Supervisor, Polianka.Core.Supervisor)
    {:ok, _} = Supervisor.start_child(Polianka.Supervisor, Polianka.Edge.Supervisor)
    h = Polianka.Health.report()
    assert h.ok and h.proto == Polianka.Protocol.Generated.proto_version()
    assert h.topics == 0
    # killing a core child does not take the sessions supervisor down
    sess = Process.whereis(Polianka.Sessions)
    Process.exit(Process.whereis(Polianka.Topics), :kill)
    Process.sleep(50)
    assert Process.whereis(Polianka.Topics)
    assert Process.whereis(Polianka.Sessions) == sess
    for c <- [Polianka.Core.Supervisor, Polianka.Edge.Supervisor] do
      Supervisor.terminate_child(Polianka.Supervisor, c)
      Supervisor.delete_child(Polianka.Supervisor, c)
    end
  end
end
