defmodule Polianka.Session.ForeignPromptTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server

  defp d, do: %Server.Data{id: "s1", jsid: "j1", link: nil, subs: %{make_ref() => self()}}
  defp h(msgs), do: Enum.map(msgs, fn {r, c} -> %{"role" => r, "content" => c} end)

  defp users do
    receive do
      {:session_event, "s1", %{"ev" => "user"} = ev} -> [ev | users()]
    after 0 -> []
    end
  end

  test "a prompt typed in a TUI reaches the transcript once; our own prompts are not repeated" do
    msgs = h([{"user", "old"}, {"assistant", "a"}, {"user", "from tui"}])
    d1 = Server.foreign_users(d(), msgs)
    assert [%{"text" => "from tui", "via" => "tui", "id" => id}] = users()
    assert id == "j1:user:hist:2:" <> binary_part(Base.encode16(:crypto.hash(:sha256, "from tui"), case: :lower), 0, 8)
    # our own prompt, then another TUI prompt
    d2 = Map.put(d1, :own_sent, ["mine"])
    more = msgs ++ h([{"assistant", "b"}, {"user", "mine"}, {"assistant", "c"}, {"user", "tui 2"}])
    d3 = Server.foreign_users(d2, more)
    assert [%{"text" => "tui 2"}] = users()
    assert d3.own_sent == []
    # re-fetching the same history emits nothing
    Server.foreign_users(d3, more)
    assert users() == []
  end
end
