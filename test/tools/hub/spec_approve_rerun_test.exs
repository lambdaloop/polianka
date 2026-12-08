defmodule Polianka.Tools.Hub.SpecApproveRerunTest do
  # hub_approve on a spec card parks on its answer, then the build runs again with a fresh projection that
  # already shows the card answered. That rerun must report the approval, not "the spec card is answered"
  # (live 2026-12-08: the manager's approvals were applied but each one answered with that error).
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub.EdgeIo
  alias Polianka.Tools.Hub.SpecDelegation

  @ctx %{proj: %{tables: %{}}, topic: "t1"}

  defp spec(status), do: %{"id" => "a1", "irreversible_class" => "build_spec", "status" => status, "session" => "s1"}

  test "an open spec card is approved; an answered one is refused" do
    assert {:ok, %{kind: "build_spec"}, _} = SpecDelegation.check(spec("open"), "approve", @ctx)
    assert {:error, "the spec card is answered"} = SpecDelegation.check(spec("answered"), "approve", @ctx)
  end

  test "the rerun after this approve's own answer accepts the card it answered" do
    Process.put(:pk_io, %{{:spec_answer, "a1"} => {:ok, {:ok, %{}}}})
    assert EdgeIo.io_done(:spec_answer) == "a1"
    assert {:ok, %{kind: "build_spec"}, _} = SpecDelegation.check(spec("answered"), "approve", @ctx)
    # another card answered elsewhere is still refused
    assert {:error, _} = SpecDelegation.check(%{spec("answered") | "id" => "a2"}, "approve", @ctx)
  end
end
