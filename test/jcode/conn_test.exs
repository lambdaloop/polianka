defmodule Polianka.Jcode.ConnTest do
  use ExUnit.Case, async: true
  alias Polianka.Jcode.Conn

  test "hello asks for continue_on_disconnect and a version range jcode v1 accepts" do
    h = Conn.hello_frame("polianka-elixir/test", true)
    assert h.continue_on_disconnect == true
    # jcode bridge: compatible iff min_version <= API_VERSION_MAJOR(1) <= max_version
    assert h.min_version <= 1 and h.max_version >= 1
    assert h.min_version == Enum.min(Conn.versions())
    assert h.max_version == Enum.max(Conn.versions())
    refute Map.has_key?(Conn.hello_frame("jcode-ios/x", false), :continue_on_disconnect)
  end

  test "versions are current and previous only" do
    vs = Conn.versions()
    assert length(vs) in 1..2
    assert Enum.max(vs) - Enum.min(vs) <= 1
    assert Conn.version_ok?(1)
    refute Conn.version_ok?(Enum.max(vs) + 1)
    refute Conn.version_ok?(nil)
  end

  test "owner token only when the daemon can reattach" do
    tools = %{"enabled" => ["read"], owner_token: "spoof"}
    assert Conn.tool_config(tools, false, "t" <> String.duplicate("x", 31)) == %{"enabled" => ["read"]}
    cfg = Conn.tool_config(tools, true, "tok")
    assert cfg["owner_token"] == "tok" and cfg["owner_grace_ms"] == 600_000
    assert Conn.tool_config(tools, true, nil) == %{"enabled" => ["read"]}
  end

  test "framing splits lines and skips blanks" do
    assert Conn.take_line("\n{\"a\":1}\nrest") == {:line, "{\"a\":1}", "rest"}
    assert Conn.take_line("partial") == :more
    assert IO.iodata_to_binary(Conn.encode(%{"a" => 1})) == "{\"a\":1}\n"
    assert Conn.max_line() >= 1024 * 1024
  end

  test "an oversized frame is dropped, the connection stays up and the next frame arrives" do
    {:ok, sock} = :gen_udp.open(0)
    st = %Conn.State{sock: sock, owner: self()}
    big = ~s({"ev":"history","reply_to":7,"messages":") <> String.duplicate("x", Conn.max_line() + 10)
    {:noreply, st} = Conn.handle_info({:tcp, sock, big}, st)
    assert st.buf == "" and st.skip.bytes > Conn.max_line()
    {:noreply, st} = Conn.handle_info({:tcp, sock, String.duplicate("y", 1000)}, st)
    {:noreply, st} = Conn.handle_info({:tcp, sock, ~s(yy"}\n{"ev":"pong"}\n)}, st)

    assert_receive {:jcode, _,
                    %Polianka.Boundary.JcodeFrame{
                      ev: "frame_dropped",
                      extra: %{"orig_ev" => "history", "reply_to" => 7, "bytes" => b}
                    }}

    assert b > Conn.max_line() + 1000
    assert_receive {:jcode, _, %Polianka.Boundary.JcodeFrame{ev: "pong"}}
    assert st.skip == nil and st.buf == ""
    :gen_udp.close(sock)
  end

  test "a dropped tool_call frame keeps its call_id" do
    {:ok, sock} = :gen_udp.open(0)
    st = %Conn.State{sock: sock, owner: self()}
    big = ~s({"ev":"tool_call","call_id":"cX","input":") <> String.duplicate("x", Conn.max_line() + 10)
    {:noreply, st} = Conn.handle_info({:tcp, sock, big}, st)
    {:noreply, _} = Conn.handle_info({:tcp, sock, ~s("}\n)}, st)

    assert_receive {:jcode, _,
                    %Polianka.Boundary.JcodeFrame{
                      ev: "frame_dropped",
                      extra: %{"orig_ev" => "tool_call", "call_id" => "cX"}
                    }}

    :gen_udp.close(sock)
  end

  test "adopting a new socket forgets the skip state of the previous one" do
    {:ok, sock} = :gen_udp.open(0)
    st = %Conn.State{sock: sock, owner: self(), skip: %{head: "", bytes: 5}, buf: "junk"}
    {:reply, :ok, st} = Conn.handle_call({:adopt, sock, %{}, self()}, nil, st)
    assert st.skip == nil and st.buf == ""
    :gen_udp.close(sock)
  end
end
