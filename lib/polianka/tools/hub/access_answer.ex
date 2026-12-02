defmodule Polianka.Tools.Hub.AccessAnswer do
  @moduledoc """
  The texts of an answered access request card: what the session and the manager are told. The
  decider is named as it is: the manager for a card routed to it (Lili sees none), else Lili.
  """

  defp deciders(%{"route" => "manager"}), do: {"The manager", "You"}
  defp deciders(_acc), do: {"Lili", "Lili"}

  @doc """
  Returns the texts as TS accessrt.ts onAnswer:
  `{:deny, session_text, manager_text}` or `{:allow, next_access, session_text, manager_text}`
  (`next_access` is the edited access for "edit"). The edge runtime applies an allow (grant,
  restart with the new profile at the turn boundary) and queues `session_text` for after the
  restart; a deny is delivered at once (see `access_answered/5`).
  """
  def access_answer(ask, ans) do
    acc = ask["access"] || %{}

    case ans["option"] || ans["choice"] do
      o when o in ["allow", "edit"] -> allowed(ask["id"], acc, o, ans)
      _ -> denied(ask["id"], acc, ans["text"])
    end
  end

  defp allowed(id, acc, opt, ans) do
    {by, mby} = deciders(acc)
    name = acc["session_name"] || acc["session"]
    next = if opt == "edit" and is_map(ans["access"]), do: ans["access"], else: acc["proposed"]
    word = if opt == "edit", do: "allowed (edited)", else: "allowed"
    line = Polianka.Root.Access.access_line(next || %{})

    {:allow, next,
     "[polianka] access granted: #{line} (applies now). #{by} #{word} request #{id}; your sandbox was restarted with it at this tool call. Re-run what was blocked and continue.",
     "[polianka access] #{mby} allowed #{name}'s access request #{id}: #{line}."}
  end

  defp denied(id, acc, text) do
    {by, mby} = deciders(acc)
    name = acc["session_name"] || acc["session"]
    lines = Enum.join(acc["lines_add"] || acc["lines"] || [], " · ")
    quote_ = if is_binary(text) and String.trim(text) != "", do: ": \"#{String.trim(text)}\"", else: ""
    tail = if acc["meanwhile"], do: "", else: " or report what you can't do"

    {:deny,
     "[polianka access] #{by} denied your access request #{id} (#{lines})#{quote_}. Don't retry it or work around it; continue without it#{tail}.",
     "[polianka access] #{mby} denied #{name}'s access request #{id}."}
  end
end
