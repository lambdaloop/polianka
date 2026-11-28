defmodule Polianka.Edge.RpcErrorsTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.Rpc

  defmodule Sess do
    def request(_id, _body), do: :ok
    def send_message(_id, _msg), do: :ok
    def send_message(_id, _msg, _opts), do: :ok
  end

  defp st, do: %{o: [session: Sess]}

  test "an unknown rpc type is an error, not a skipped :ok" do
    assert {:error, msg} = Rpc.rpc(st(), %{"id" => "s1"}, %{"type" => "frobnicate"})
    assert msg =~ "unknown rpc type"
  end

  test "set_thinking_level without a level is an error" do
    assert {:error, msg} = Rpc.rpc(st(), %{"id" => "s1"}, %{"type" => "set_thinking_level"})
    assert msg =~ "no level"
  end

  test "a known request still succeeds" do
    assert :ok = Rpc.rpc(st(), %{"id" => "s1"}, %{"type" => "prompt", "message" => "hi"})
  end
end
