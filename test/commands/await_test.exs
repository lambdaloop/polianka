defmodule Polianka.Commands.AwaitTest do
  use ExUnit.Case, async: false

  setup do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    :ok
  end

  test "await returns the result broadcast for the command id" do
    id = "c-" <> Integer.to_string(System.unique_integer([:positive]))
    spawn(fn ->
      Process.sleep(50)
      Phoenix.PubSub.broadcast(Polianka.PubSub, "cmd:" <> id, {:command_result, id, %{"id" => id, "status" => "ok"}})
    end)

    assert {:ok, %{"status" => "ok"}} = Polianka.Commands.await("no-such-topic", id, 2_000)
  end

  test "await times out without a result" do
    assert {:error, :timeout} = Polianka.Commands.await("no-such-topic", "c-none", 20)
  end
end
