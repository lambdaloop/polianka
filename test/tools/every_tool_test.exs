defmodule Polianka.Tools.EveryToolTest do
  @moduledoc """
  Every session is offered every tool, described the same way. Manager-only tools are refused by
  permission when a child calls them, and the manager is refused the build tools hub_spec and hub_fix.
  """
  use ExUnit.Case, async: true

  alias Polianka.Tools
  alias Polianka.Tools.Files

  test "every role gets the same tool specs, names and descriptions" do
    base = Tools.specs("manager")

    for role <- ~w(thread operator builder worker studio reviewer treevee_init research build) do
      assert Tools.specs(role) == base, role
    end

    names = Enum.map(base, & &1["name"])
    for n <- ~w(hub_spawn hub_session hub_spec hub_fix hub_worktree contact_parent hub_watch), do: assert(n in names)
  end

  test "the manager is refused hub_spec and hub_fix, a builder is not refused by role" do
    ctx = %{role: "manager", session_id: "s_root", root_sid: "s_root", topic: "t1"}

    for t <- ~w(hub_spec hub_fix) do
      assert {:error, "refused: manager: " <> _} = Files.call(ctx, t, %{"op" => "status"})
    end

    kid = %{ctx | role: "builder", session_id: "s_kid"}
    refute match?({:error, "refused: manager: " <> _}, safe(fn -> Files.call(kid, "hub_spec", %{"op" => "status"}) end))
  end

  defp safe(f) do
    f.()
  rescue
    e -> {:error, Exception.message(e)}
  end
end
