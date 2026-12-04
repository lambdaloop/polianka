defmodule Polianka.Tools.Hub.ActionCardsTest do
  # The topic's manager may approve or decline an action card of its own topic under manager_all; standing
  # grants and other topics' cards are refused.
  use ExUnit.Case, async: false

  alias Polianka.ApprovalMode
  alias Polianka.Tools.Hub.ActionCards

  setup do
    dir = Path.join(System.tmp_dir!(), "action-cards-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Polianka.Config.put_test(:data_dir, dir)
    Polianka.Config.put_test(:approval_mode_default, "manager_all")
    on_exit(fn -> File.rm_rf!(dir) end)
    :ok
  end

  @ask %{
    "id" => "a1",
    "topic" => "t1",
    "session" => "s1",
    "irreversible_class" => "action",
    "route" => "manager",
    "status" => "open"
  }

  test "the manager may approve an action card of its own topic" do
    assert {:ok, chk} = ActionCards.check(@ask, "approve", %{topic: "t1"})
    assert chk.kind == "action"
    assert chk.class == "action"
    assert chk.session == "s1"
  end

  test "the manager may decline an action card of its own topic" do
    assert {:ok, _} = ActionCards.check(@ask, "reject", %{topic: "t1"})
  end

  test "a standing grant option is refused to the manager" do
    assert {:error, why} = ActionCards.check(@ask, "grant_topic", %{topic: "t1"})
    assert why =~ "standing grants are Lili's"
  end

  test "an action card of another topic is refused" do
    assert {:error, why} = ActionCards.check(@ask, "approve", %{topic: "t2"})
    assert why =~ "not this topic's"
  end

  test "a card not routed to the manager is left alone" do
    assert {:error, nil} = ActionCards.check(%{@ask | "route" => "human"}, "approve", %{topic: "t1"})
  end

  test "a context with no topic refuses the card" do
    assert {:error, _} = ActionCards.check(@ask, "approve", %{})
  end

  test "a topic whose mode keeps action cards with Lili refuses the manager" do
    ApprovalMode.record("t1", "human_all")
    assert {:error, why} = ActionCards.check(@ask, "approve", %{topic: "t1"})
    assert why =~ "Lili's to decide"
  end
end
