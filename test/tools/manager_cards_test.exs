defmodule Polianka.Tools.ManagerCardsTest do
  # A fix diff and an action card have no bound that lets the manager approve them, so the topic's
  # manager gets the card with its refusal and its decline option only. Lili gets no card for them.
  use ExUnit.Case, async: false

  alias Polianka.ApprovalMode
  alias Polianka.Tools.ManagerCards

  setup do
    dir = Path.join(System.tmp_dir!(), "manager-cards-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Polianka.Config.put_test(:data_dir, dir)
    Polianka.Config.put_test(:approval_mode_default, "manager_all")
    on_exit(fn -> File.rm_rf!(dir) end)
    :ok
  end

  defp fix_card do
    %{
      "kind" => "review",
      "irreversible_class" => "fix_diff",
      "takeaway" => "Approve fix f1",
      "body" => "Diff",
      "options" => [
        %{"id" => "approve", "label" => "Approve and commit"},
        %{"id" => "edit", "label" => "Edit diagnosis"},
        %{"id" => "reject", "label" => "Reject"},
        %{"id" => "spec", "label" => "Make it a build spec"}
      ]
    }
  end

  defp action_card do
    %{
      "irreversible_class" => "action",
      "takeaway" => "Run deploy?",
      "body" => "run it",
      "options" => [%{"id" => "approve", "label" => "Approve"}, %{"id" => "reject", "label" => "Reject"}]
    }
  end

  defp ids(ask), do: Enum.map(ask["options"], & &1["id"])

  test "a fix diff goes to the manager, which may only reject it" do
    routed = ManagerCards.route(fix_card(), %{topic: "t1"})
    assert routed["route"] == "manager"
    assert routed["refusal"] =~ "fix diff"
    assert ids(routed) == ["reject"]
  end

  test "an action card goes to the manager, which may only reject it" do
    routed = ManagerCards.route(action_card(), %{topic: "t1"})
    assert routed["route"] == "manager"
    assert routed["refusal"] =~ "standing grant"
    assert ids(routed) == ["reject"]
  end

  test "the tracked-code audit card goes to the manager, which may only revert it" do
    card = Polianka.Root.Audit.card(["a.ex"], ["kid"], "dev/guards/x.patch", ["s_kid"])
    routed = ManagerCards.route(card, %{topic: "t_audit_mgr"})
    assert routed["route"] == "manager"
    assert routed["refusal"] =~ "revert"
    assert ids(routed) == ["revert"]
  end

  test "a topic whose approval mode keeps these with Lili leaves the cards unrouted" do
    ApprovalMode.record("t_human", "human_all")
    assert ManagerCards.route(fix_card(), %{topic: "t_human"}) == fix_card()
    assert ManagerCards.route(action_card(), %{topic: "t_human"}) == action_card()
  end

  test "a card with no topic and other classes are left alone" do
    assert ManagerCards.route(fix_card(), %{}) == fix_card()
    card = %{"irreversible_class" => "publish", "options" => []}
    assert ManagerCards.route(card, %{topic: "t1"}) == card
  end
end
