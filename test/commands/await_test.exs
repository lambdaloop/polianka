defmodule Polianka.Commands.AwaitTest do
  use ExUnit.Case, async: false

  alias Polianka.Tools.Hub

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

  test "a result that lands while the command is read leaves no stray message behind" do
    id = "topic:c-" <> Integer.to_string(System.unique_integer([:positive]))

    status = fn id ->
      Phoenix.PubSub.broadcast(Polianka.PubSub, "cmd:" <> id, {:command_result, id, %{"status" => "applied"}})
      %{"status" => "applied"}
    end

    assert {:ok, %{"status" => "applied"}} = Polianka.Commands.await(nil, id, 1_000, status: status)
    refute_received {:command_result, _, _}
  end

  test "await times out without a result" do
    assert {:error, :timeout} = Polianka.Commands.await("no-such-topic", "c-none", 20)
  end

  describe "a command acked by EdgeLink.Core" do
    test "await wakes on the core's broadcast under its idem key" do
      id = "topic:c-" <> Integer.to_string(System.unique_integer([:positive]))
      status = fn _ -> %{"status" => "pending"} end

      spawn(fn ->
        Process.sleep(50)
        Phoenix.PubSub.broadcast(Polianka.PubSub, "cmd:" <> id, {:command_result, id, %{"status" => "applied"}})
      end)

      assert {:ok, %{"status" => "applied"}} = Polianka.Commands.await(nil, id, 2_000, status: status)
    end

    test "await re-reads a core that does not broadcast, and ends at the deadline" do
      {:ok, n} = Agent.start_link(fn -> 0 end)

      status = fn _ ->
        if Agent.get_and_update(n, &{&1, &1 + 1}) >= 2,
          do: %{"status" => "failed", "result" => %{"error" => "boom"}},
          else: %{"status" => "pending"}
      end

      assert {:ok, %{"result" => %{"error" => "boom"}}} =
               Polianka.Commands.await(nil, "topic:c-reread", 2_000, status: status)

      assert {:error, :timeout} = Polianka.Commands.await(nil, "topic:c-never", 50, status: fn _ -> nil end)
    end

    test "Tools.Hub.await_ack answers :ok, an error, or :pending from the core's status" do
      defmodule AckCore do
        use GenServer
        def init(m), do: {:ok, m}
        def handle_call({:command_status, id}, _f, m), do: {:reply, m[id], m}
      end

      {:ok, core} =
        GenServer.start_link(AckCore, %{
          "a" => %{"status" => "applied", "result" => %{}},
          "b" => %{"status" => "applied", "result" => %{"accepted" => false, "error" => "no seat"}},
          "c" => %{"status" => "expired"}
        })

      later = System.monotonic_time(:millisecond) + 100
      assert :ok = Hub.await_ack(core, "a", later)
      assert {:error, "no seat"} = Hub.await_ack(core, "b", later)
      assert {:error, "resume failed: " <> _} = Hub.await_ack(core, "c", later)
      assert :pending = Hub.await_ack(core, "none", System.monotonic_time(:millisecond) + 30)
    end
  end
end
