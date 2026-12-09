defmodule Polianka.ApprovalModeTest do
  use ExUnit.Case, async: false

  alias Polianka.Access.Envelope
  alias Polianka.ApprovalMode
  alias Polianka.Broker.Glue
  alias Polianka.Tools.Hub.BrokerCards

  setup do
    dir = Path.join(System.tmp_dir!(), "approval-mode-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Polianka.Config.put_test(:data_dir, dir)
    Polianka.Config.put_test(:approval_mode_default, "manager_all")
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, mode_file: Path.join(dir, "approval_modes.json")}
  end

  defp req(cls, argv, extra \\ %{}) do
    Map.merge(%{"class" => cls, "argv" => argv, "cwd" => "/work/repo", "paths" => []}, extra)
  end

  defp publish_spec, do: %{"class" => "publish", "session" => "s1", "options" => [%{"id" => "topic"}]}

  test "the three modes and the classes the manager decides under each" do
    assert ApprovalMode.modes() == ~w(manager_all manager_routine_lili_irreversible human_all)

    # access requests and broker cards (jobs, publish, upload, data_delete) go to the topic's manager in every
    # mode: Lili approves none of them (02:23Z rule, only the session-start card reaches her)
    for m <- ApprovalMode.modes(),
        c <- ~w(jobs publish upload data_delete access),
        do: assert(ApprovalMode.manager_decides?(m, c))

    # the mode still decides the other classes
    for c <- ~w(fix_diff action), do: assert(ApprovalMode.manager_decides?("manager_all", c))

    for m <- ~w(manager_routine_lili_irreversible human_all),
        c <- ~w(fix_diff action),
        do: refute(ApprovalMode.manager_decides?(m, c))

    refute ApprovalMode.manager_decides?("manager_all", nil)
    # a bogus mode never takes a broker card away from the manager
    assert ApprovalMode.manager_decides?("bogus", "jobs")
  end

  test "a topic with no row uses the default, and a recorded row wins", %{mode_file: file} do
    assert ApprovalMode.for_topic("t1", file) == "manager_all"
    ApprovalMode.record("t1", "human_all", file)
    assert ApprovalMode.for_topic("t1", file) == "human_all"
    assert ApprovalMode.for_topic("t2", file) == "manager_all"
  end

  test "the approval_mode_default config key sets the mode of topics with no row", %{mode_file: file} do
    Polianka.Config.put_test(:approval_mode_default, "human_all")
    assert ApprovalMode.for_topic("t1", file) == "human_all"
  end

  test "an unknown default or stored mode fails closed to human_all", %{mode_file: file} do
    Polianka.Config.put_test(:approval_mode_default, "anything")
    assert ApprovalMode.default() == "human_all"

    ApprovalMode.record("t9", "bogus", file)
    assert ApprovalMode.for_topic("t9", file) == "human_all"
  end

  test "the settings check refuses an unknown approval mode and accepts the three" do
    keys = ~w(approval_mode)
    assert {:error, msg} = Envelope.check("t1", %{"approval_mode" => "nope"}, keys)
    assert msg =~ "approval_mode must be one of"

    for m <- ApprovalMode.modes(), do: assert(:ok == Envelope.check("t1", %{"approval_mode" => m}, keys))
  end

  describe "Glue.manager_route sends every broker card to the manager" do
    for mode <- ~w(manager_all manager_routine_lili_irreversible human_all) do
      test "#{mode}: an in-bounds publish goes to the manager, once or deny" do
        ApprovalMode.record("t1", unquote(mode))
        r = req("publish", ["git", "push", "origin", "main"])

        routed = Glue.manager_route(publish_spec(), r, "t1", "/none/grants.json")
        assert routed["route"] == "manager"
        assert Enum.map(routed["options"], & &1["id"]) == ["once", "once_lift", "deny"]
      end
    end

    test "a request that names no class (hub_run_approved ignores it) still goes to the manager" do
      r = %{"argv" => ["sbatch", "job.sh"], "cwd" => "/work/repo", "paths" => [], "class" => nil}
      routed = Glue.manager_route(%{"irreversible_class" => "jobs", "session" => "s1"}, r, "no-row-topic")
      assert routed["route"] == "manager"
    end
  end

  test "the manager may answer a publish card in any mode" do
    ApprovalMode.record("t1", "human_all")
    ask = %{"argv" => ["git", "push", "origin", "main"], "cwd" => "/work/repo", "paths" => [], "session" => "s1"}

    assert {:ok, %{kind: "publish"}} = BrokerCards.check(ask, "publish", "once", %{topic: "t1"})
  end
end
