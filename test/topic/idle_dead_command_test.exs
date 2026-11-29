defmodule Polianka.Topic.IdleDeadCommandTest do
  use ExUnit.Case, async: true

  alias Polianka.Topic.Idle

  test "B132: a dead or expired command does not hold the topic open, a sent one does" do
    st = fn status -> %{commands: %{"c1" => %{"status" => status}}} end

    for done <- ["ok", "failed", "error", "expired", "dead"],
        do: assert(Idle.server_holders(st.(done)) == [], done)

    assert Idle.server_holders(st.("sent")) == [:open_command]
  end
end
