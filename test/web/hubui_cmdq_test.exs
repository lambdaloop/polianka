defmodule PoliankaWeb.HubuiCmdqTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.SessionLive

  defmodule FakeRead do
    def mark_seen("n1"), do: {:ok, %{"prev" => 3, "seen" => 7}}
    def commands("n1"), do: {:ok, [%{"id" => "c1", "op" => "kill", "status" => "queued", "topic" => "t1"}]}
  end

  defmodule FakeActions do
    def resend_command(cid, opts) do
      send(Application.get_env(:polianka, :hubui_test_pid), {:resend, cid, opts})
      {:ok, %{"id" => "c2"}}
    end
  end

  setup do
    for k <- [:test_web_read, :test_web_actions, :hubui_test_pid], do: Application.delete_env(:polianka, k)
    Polianka.Config.put_test(:test_web_read, FakeRead)
    Polianka.Config.put_test(:test_web_actions, FakeActions)
    Application.put_env(:polianka, :hubui_test_pid, self())

    on_exit(fn ->
      for k <- [:test_web_read, :test_web_actions, :hubui_test_pid],
          do: Application.delete_env(:polianka, k)
    end)
  end

  test "90/103: the composer queue loads a session's commands and resends one" do
    sock = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: "n1", node: nil, cmds: [], send_error: nil}}
    {:noreply, sock} = SessionLive.handle_info(:load_cmds, sock)
    assert [%{"id" => "c1"}] = sock.assigns.cmds
    {:noreply, sock} = SessionLive.handle_event("cmd_resend", %{"cid" => "c1"}, sock)
    assert_received {:resend, "c1", [topic: "t1"]}
    assert sock.assigns.send_error == nil
  end

  test "82: the session marks itself seen and keeps the previous mark" do
    sock = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: "n1", node: nil}}
    {:noreply, sock} = SessionLive.handle_info(:mark_seen, sock)
    assert sock.assigns.seen_prev == 3 and sock.assigns.seen_now == 7
  end
end
