defmodule Polianka.Harness.Jcode.SteerIdTest do
  # Steer event ids must not repeat across BEAM boots or topics: the event store keeps ids global, so a reused
  # id is silently dropped by the hub replica
  use ExUnit.Case, async: true
  alias Polianka.Harness.Jcode.Acks

  test "fresh steer ids carry a random part and are unique in a large sample" do
    ids = for _ <- 1..5_000, do: Acks.steer_id(%{}, %{})
    assert Enum.all?(ids, &Regex.match?(~r/\Asteer-[0-9a-f]{18}\z/, &1))
    assert length(Enum.uniq(ids)) == 5_000
  end
end
