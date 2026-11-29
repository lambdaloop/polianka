defmodule Polianka.Session.ForeignPromptTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server

  defp d, do: %Server.Data{id: "s1", jsid: "j1", link: nil, subs: %{make_ref() => self()}}
  defp h(msgs), do: Enum.map(msgs, fn {r, c} -> %{"role" => r, "content" => c} end)

  defp users do
    receive do
      {:session_event, "s1", %{"ev" => "user"} = ev} -> [ev | users()]
    after
      0 -> []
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

  test "the complete gate's last_human: only Lili's typed rows, never agent messages or harness notices" do
    msgs = h([{"user", "go"}, {"assistant", "a"}])
    d1 = Server.foreign_users(d(), msgs)
    [_] = users()
    row = "[2026-11-23T01:12:34.000Z] mark stuff done\n<system-reminder>ctx</system-reminder>"
    d2 = Server.foreign_users(d1, msgs ++ h([{"user", row}]))
    assert [%{"actor" => "human", "via" => "tui"}] = users()
    assert %{"text" => "mark stuff done"} = d2.last_human

    noise = [
      ~s{[polianka] message from kid (reply with hub_send to "kid"):\nall green},
      "[from kid] all green",
      "[Background Task Completed]\nTask: abc (bash)",
      "<system-reminder>only a reminder</system-reminder>",
      "Agent kid finished their work and is ready for more."
    ]

    d3 = Server.foreign_users(d2, (msgs ++ h([{"user", row}]) ++ Enum.map(noise, &{"user", &1})) |> h_keep())
    assert users() == []
    assert %{"text" => "mark stuff done"} = d3.last_human
  end

  test "B236: a history that shrank below the saved index still yields the newest prompt" do
    d0 = Map.put(d(), :hist_seen, 50)
    d1 = Server.foreign_users(d0, h([{"user", "old"}, {"assistant", "a"}, {"user", "after compaction"}]))
    assert [%{"text" => "after compaction"}] = users()
    assert d1.hist_seen == 3
  end

  defp h_keep(list),
    do:
      Enum.map(list, fn
        {r, c} -> %{"role" => r, "content" => c}
        m -> m
      end)
end
