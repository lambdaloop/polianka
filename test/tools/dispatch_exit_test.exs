defmodule Polianka.Tools.DispatchExitTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Polianka.Tools.Dispatch

  defmodule Dying do
    use GenServer
    def start_link(topic), do: GenServer.start_link(__MODULE__, topic)
    @impl true
    def init(topic) do
      {:ok, _} = Registry.register(Polianka.Registry, {:topic, topic}, nil)
      {:ok, topic}
    end

    @impl true
    def handle_call({:tool, _, _}, _from, st), do: {:stop, :boom, st}
  end

  test "a topic server that dies mid call gives an error frame to retry, not an exit" do
    topic = "tp_dying_#{System.unique_integer([:positive])}"
    Process.flag(:trap_exit, true)
    {:ok, _} = Dying.start_link(topic)

    frame = %{
      "t" => "tool_req",
      "req_id" => "01HZZZZZZZZZZZZZZZZZZZZZZZ",
      "topic" => topic,
      "tool" => "hub_post",
      "args" => %{}
    }

    log =
      capture_log(fn ->
        assert %{"t" => "tool_res", "ok" => false, "retry" => true, "req_id" => "01HZZZZZZZZZZZZZZZZZZZZZZZ"} =
                 res =
                 Dispatch.handle(frame)

        assert res["text"] =~ "retry"
      end)

    assert log =~ "topic server went away"
    assert {:error, text} = Polianka.Tools.Ctx.res_data(Dispatch.handle(frame))
    assert text =~ "retry"
  end
end
