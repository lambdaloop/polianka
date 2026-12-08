defmodule PoliankaWeb.HubuiCmdqTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.SessionLive

  defmodule FakeRead do
    def mark_seen("n1"), do: {:ok, %{"prev" => 3, "seen" => 7}}
    def commands("n1"), do: {:ok, [%{"id" => "c1", "op" => "kill", "status" => "queued", "topic" => "t1"}]}
  end

  defmodule FakeActions do
    def retry_command(cid, opts) do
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

  # start_async is a no-op on a socket that is not connected, so the test applies the result the read task returns
  test "90/103: the composer queue loads a session's commands and resends one" do
    sock = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: "n1", node: nil, cmds: [], send_error: nil}}
    {:ok, cs} = Data.read(:commands, ["n1"])
    {:noreply, sock} = SessionLive.handle_async(:cmds, {:ok, {"n1", {:ok, cs}}}, sock)
    assert [%{"id" => "c1"}] = sock.assigns.cmds
    {:noreply, sock} = SessionLive.handle_event("cmd_resend", %{"cid" => "c1"}, sock)
    assert_received {:resend, "c1", [topic: "t1"]}
    assert sock.assigns.send_error == nil
  end

  test "a command result for another session is dropped" do
    sock = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: "n1", node: nil, cmds: [], send_error: nil}}
    {:noreply, sock} = SessionLive.handle_async(:cmds, {:ok, {"n2", {:ok, [%{"id" => "c9"}]}}}, sock)
    assert sock.assigns.cmds == []
  end

  test "82: the session marks itself seen and keeps the previous mark" do
    sock = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: "n1", node: nil}}
    {:noreply, _} = SessionLive.handle_info(:mark_seen, sock)
    {:ok, seen} = Data.read(:mark_seen, ["n1"])
    {:noreply, sock} = SessionLive.handle_async(:mark_seen, {:ok, {"n1", {:ok, seen}}}, sock)
    assert sock.assigns.seen_prev == 3 and sock.assigns.seen_now == 7
  end

  test "a mark result for another session is dropped" do
    sock = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, nid: "n1", node: nil}}
    {:noreply, sock} = SessionLive.handle_async(:mark_seen, {:ok, {"n2", {:ok, %{"prev" => 1, "seen" => 2}}}}, sock)
    refute Map.has_key?(sock.assigns, :seen_prev)
  end
end
