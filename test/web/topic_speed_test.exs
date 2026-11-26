defmodule PoliankaWeb.TopicSpeedTest do
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest
  import Plug.Test

  defmodule FakeRead do
    def topic("t1"), do: {:ok, %{manager: "n_mgr"}}
    def topic(_), do: {:ok, %{manager: nil}}
  end

  setup do
    old = Application.get_env(:polianka, :test_web_read)
    Polianka.Config.put_test(:test_web_read, FakeRead)

    on_exit(fn ->
      if old,
        do: Polianka.Config.put_test(:test_web_read, old),
        else: Polianka.Config.delete_test(:test_web_read)
    end)
  end

  defp req(tid), do: %{conn(:get, "/t/#{tid}") | path_params: %{"tid" => tid}}

  test "GET /t/:tid 302s to the manager's session before any LiveView mounts" do
    conn = PoliankaWeb.TopicRedirect.call(req("t1"), [])
    assert conn.halted and conn.status == 302
    assert Plug.Conn.get_resp_header(conn, "location") == ["/n/n_mgr"]
  end

  test "a topic without a manager falls through to the overview" do
    conn = PoliankaWeb.TopicRedirect.call(req("t2"), [])
    refute conn.halted
    assert conn.status == nil
  end

  test "a closed claim renders only its summary line; the card comes once opened" do
    it = %{id: "r1", at: nil, node_name: "w", cl: %{title: "Claim title"}}
    closed = render_component(&PoliankaWeb.TopicLive.tcl/1, it: it)
    assert closed =~ "Claim title" and closed =~ ~s(phx-click="fold")
    refute closed =~ " open"
    refute closed =~ "<div"
  end
end
