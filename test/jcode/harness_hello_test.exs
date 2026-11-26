defmodule Polianka.Jcode.HarnessHelloTest do
  use ExUnit.Case, async: true
  alias Polianka.Harness.Jcode.Hello
  alias Polianka.Jcode.Conn
  alias Polianka.Test.FakeHarnessPeer, as: Peer

  defp handshake(mode, opts) do
    peer = {path, _, _} = Peer.start(mode, self())
    on_exit(fn -> Peer.stop(peer) end)
    {:ok, sock, info} = Conn.handshake([socket: path, cwd: "/tmp", tools: %{}] ++ opts)
    :gen_tcp.close(sock)
    info
  end

  defp hellos do
    receive do
      {:peer_got, _, %{"req" => "hello"} = f} -> [f | hellos()]
    after 50 -> []
    end
  end

  test "flag off: hello asks for no caps and is the same as before" do
    info = handshake(:v2, [])
    assert [h] = hellos()
    refute Map.has_key?(h, "caps_wanted") or Map.has_key?(h, "lifetime")
    assert h["continue_on_disconnect"] == true and h["client"] == "polianka-elixir/0.2.0"
    assert info.granted == [] and info.branch == :legacy
  end

  test "flag on against a v2 daemon: caps granted, lifetime explicit, one hello, no mobile name" do
    info = handshake(:v2, harness_v2: true)
    assert [h] = hellos()
    assert h["caps_wanted"] == Hello.wanted()
    assert h["lifetime"] == %{"on_disconnect" => "continue", "owner_grace_ms" => Conn.grace_ms()}
    assert info.branch == :v2 and "msg_ids" in info.granted
    assert info.early |> Enum.any?(&(&1["ev"] == "ready"))
  end

  test "flag on against an old daemon: caps refused, legacy branch with the old impersonating second hello" do
    info = handshake(:legacy, harness_v2: true)
    assert [_first, second] = hellos()
    assert second["client"] == "jcode-ios/polianka-elixir-0.2"
    assert info.granted == [] and info.branch == :legacy
  end

  test "granted ignores unknown caps and a missing field" do
    assert Hello.granted(%{"granted" => ["msg_ids", "bogus"]}) == ["msg_ids"]
    assert Hello.granted(%{}) == []
    assert Hello.branch([]) == :legacy
    assert Hello.fields(false, 1) == %{}
  end
end
