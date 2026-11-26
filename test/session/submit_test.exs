defmodule Polianka.Session.SubmitTest do
  use ExUnit.Case, async: false

  alias Polianka.Session.Server

  setup do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    :ok
  end

  test "submit/2 rejects a command that is not a send_message or steer" do
    assert {:error, :bad_command} = Server.submit("s1", %{"op" => "abort"})
    assert {:error, :bad_command} = Server.submit("s1", %{"op" => "steer"})
  end

  defmodule FakeSession do
    use GenServer
    def init(test), do: {:ok, test}

    def handle_call({op, msg}, _from, test) do
      send(test, {:got, op, msg})
      {:reply, :ok, test}
    end
  end

  test "submit/2 delivers the command through the queue with its options" do
    id = "sub-" <> Integer.to_string(System.unique_integer([:positive]))
    {:ok, _} = GenServer.start_link(FakeSession, self(), name: Server.via(id))

    assert :ok = Server.submit(id, %{"op" => "steer", "text" => "left", "cmd_id" => "c1", "actor" => "me"})
    assert_receive {:got, :steer, %{"text" => "left", "cmd_id" => "c1", "actor" => "me"}}, 2_000
    assert :ok = Server.submit(id, %{"op" => "send_message", "text" => "hi"})
    assert_receive {:got, :send_message, _}, 2_000
  end

  test "submit/2 keeps a command for a session that is not there yet and calls on_fail at the deadline" do
    id = "sub-gone-" <> Integer.to_string(System.unique_integer([:positive]))
    me = self()

    assert :ok =
             Polianka.Session.Submit.submit(id, %{"op" => "steer", "text" => "x"},
               on_fail: &send(me, {:failed, &1}),
               deadline_ms: 300
             )

    assert_receive {:failed, _}, 3_000
  end
end
