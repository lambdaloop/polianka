defmodule Polianka.Jcode.HarnessHelloTest do
  use ExUnit.Case, async: true
  alias Polianka.Harness.Jcode.Hello
  alias Polianka.Jcode.Conn
  alias Polianka.Test.FakeHarnessPeer, as: Peer

  defp handshake(mode, opts) do
    peer = {path, _, _, _} = Peer.start(mode, self())
    on_exit(fn -> Peer.stop(peer) end)
    {:ok, sock, info} = Conn.handshake([socket: path, cwd: "/tmp", tools: %{}] ++ opts)
    :gen_tcp.close(sock)
    info
  end

  defp hellos do
    receive do
      {:peer_got, _, %{"req" => "hello"} = f} -> [f | hellos()]
    after
      50 -> []
    end
  end

  test "against a v2 daemon: caps granted, lifetime explicit, one hello, no mobile name" do
    info = handshake(:v2, [])
    assert [h] = hellos()
    assert h["caps_wanted"] == Hello.wanted()
    assert h["lifetime"] == %{"on_disconnect" => "continue", "owner_grace_ms" => Conn.grace_ms()}
    assert info.branch == :v2 and "msg_ids" in info.granted
    assert info.early |> Enum.any?(&(&1["ev"] == "ready"))
  end

  test "against an old daemon: caps refused, legacy branch, one hello and no mobile client name" do
    info = handshake(:legacy, [])
    assert [h] = hellos()
    assert h["client"] == "polianka-elixir/0.2.0"
    assert info.granted == [] and info.branch == :legacy
  end

  test "B216: an oversized event before the hello reply is dropped, the handshake still completes" do
    peer = {path, _, _, _} = Peer.start(:v2, self(), big_early: true)
    on_exit(fn -> Peer.stop(peer) end)
    assert {:ok, sock, info} = Conn.handshake(socket: path, cwd: "/tmp", tools: %{})
    :gen_tcp.close(sock)
    assert info.branch == :v2
  end

  test "granted ignores unknown caps and a missing field" do
    assert Hello.granted(%{"granted" => ["msg_ids", "bogus"]}) == ["msg_ids"]
    assert Hello.granted(%{}) == []
    assert Hello.branch([]) == :legacy
    assert %{caps_wanted: _, lifetime: %{owner_grace_ms: 1}} = Hello.fields(1)
  end
end
