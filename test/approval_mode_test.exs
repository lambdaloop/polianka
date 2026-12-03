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

    for c <- ~w(jobs publish upload data_delete access),
        do: assert(ApprovalMode.manager_decides?("manager_all", c))

    assert ApprovalMode.manager_decides?("manager_routine_lili_irreversible", "jobs")
    assert ApprovalMode.manager_decides?("manager_routine_lili_irreversible", "access")

    for c <- ~w(publish upload data_delete),
        do: refute(ApprovalMode.manager_decides?("manager_routine_lili_irreversible", c))

    for c <- ~w(jobs publish upload data_delete), do: refute(ApprovalMode.manager_decides?("human_all", c))
    # session access requests go to the manager in every mode: Lili approves none of them
    for m <- ApprovalMode.modes(), do: assert(ApprovalMode.manager_decides?(m, "access"))

    refute ApprovalMode.manager_decides?("manager_all", nil)
    refute ApprovalMode.manager_decides?("bogus", "jobs")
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

  describe "Glue.manager_route follows the topic's approval mode" do
    test "manager_all routes an in-bounds publish to the manager, once or deny" do
      ApprovalMode.record("t1", "manager_all")
      r = req("publish", ["git", "push", "origin", "main"])

      routed = Glue.manager_route(publish_spec(), r, "t1", "/none/grants.json")
      assert routed["route"] == "manager"
      assert Enum.map(routed["options"], & &1["id"]) == ["once", "deny"]
    end

    test "human_all keeps the same in-bounds publish on Lili's card" do
      ApprovalMode.record("t1", "human_all")
      spec = publish_spec()
      r = req("publish", ["git", "push", "origin", "main"])

      assert Glue.manager_route(spec, r, "t1", "/none/grants.json") == spec
    end

    test "manager_routine_lili_irreversible keeps a publish on Lili's card" do
      ApprovalMode.record("t1", "manager_routine_lili_irreversible")
      spec = publish_spec()
      r = req("publish", ["git", "push", "origin", "main"])

      assert Glue.manager_route(spec, r, "t1", "/none/grants.json") == spec
    end
  end

  test "the manager may not answer a publish card once the topic is human_all" do
    ApprovalMode.record("t1", "human_all")

    assert {:error, msg} = BrokerCards.check(%{}, "publish", "once", %{topic: "t1"})
    assert msg =~ "approval mode sends a publish to Lili"
  end
end
