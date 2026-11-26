defmodule Polianka.HarnessTest do
  use ExUnit.Case, async: true
  alias Polianka.Harness

  @groups [Harness, Harness.Wire, Harness.Models, Harness.Home]

  test "Jcode implements every callback of every harness group" do
    Code.ensure_loaded!(Harness.Jcode)

    for g <- @groups, {name, arity} <- g.behaviour_info(:callbacks) do
      assert function_exported?(Harness.Jcode, name, arity),
             "Jcode missing #{inspect(g)}.#{name}/#{arity}"
    end
  end

  test "dispatcher routes to the configured implementation" do
    assert Harness.impl() == Harness.Jcode
  end
end
