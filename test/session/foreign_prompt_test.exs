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

  test "X12: a host send that jcode wrapped (timestamp, system-reminder) is not credited to the human" do
    d0 = Map.put(d(), :own_sent, Polianka.Tools.HumanInput.note_send([], "fix the build"))
    row = "[2026-11-22T21:00:00.000Z] fix   the build\n<system-reminder>ctx</system-reminder>"
    d1 = Server.foreign_users(d0, h([{"user", row}]))
    assert users() == []
    assert d1.own_sent == []
  end
end
