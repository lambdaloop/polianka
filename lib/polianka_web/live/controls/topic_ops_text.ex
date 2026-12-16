defmodule PoliankaWeb.Controls.TopicOpsText do
  @moduledoc """
  Plain words for the topic tools' previews (merge, move, undo rename): what a plan changes, why it is
  blocked, and where a move needs access. Never shows a raw plan map.
  """
  import PoliankaWeb.Controls.Helpers, only: [plural: 1]

  @doc "The one-line preview of a folder move: where it goes, what goes along, that it can be undone."
  def say(%{"op" => "move_folder"} = p) do
    along =
      case {length(p["worktrees"] || []), length(p["roots"] || [])} do
        {0, 0} -> ""
        {w, 0} -> " with its #{count(w, "worktree")}"
        {0, r} -> " with its #{count(r, "project root")}"
        {w, r} -> " with its #{count(w, "worktree")} and #{count(r, "project root")}"
      end

    "Moves the folder from #{short(p["from"])} to #{short(p["to"])}#{along}. Other topics are not touched, and " <>
      "you can undo it right after."
  end

  def say(%{"op" => "use_folder"} = p) do
    "Uses #{short(p["to"])} as this topic's folder. Nothing on disk moves: #{short(p["from"])} stays as it is. " <>
      "New sessions start in the new folder; open ones keep theirs until they restart. You can undo it right after."
  end

  def say(_plan), do: ""

  @doc "The lines of a plan preview, in reading order."
  def lines(%{"op" => "merge"} = p) do
    from = p["from_name"] || p["from"]
    into = p["into_name"] || p["into"]

    [
      "Merges #{from} into #{into}: #{count(p["events"], "event")}, #{count(p["sessions"], "session")} and " <>
        "#{count(p["watches"], "watch")} move over.",
      "#{from} then opens as #{into}; a backup is kept.",
      "Undo: in the Undo list, splits #{from} out again."
    ]
  end

  def lines(%{"op" => "move_folder"} = p) do
    [
      "Topic folder: #{short(p["from"])} → #{short(p["to"])}",
      inside(length(p["worktrees"] || []), length(p["roots"] || [])),
      sessions(p["live_sessions"] || []),
      "Other topics stay where they are.",
      "Undo: in the Undo list, puts the folder back."
    ]
  end

  def lines(%{"op" => "rename_undo"} = p), do: ["Name goes back: #{p["from"]} → #{p["to"]}"]
  def lines(_plan), do: []

  defp inside(0, 0), do: "No worktrees or project roots inside it."

  defp inside(w, r),
    do: "#{count(w, "worktree")} and #{count(r, "project root")} inside it move with it."

  defp sessions([]), do: "Sessions: none running, so nothing blocks the move."
  defp sessions(names), do: "Sessions running: #{Enum.join(names, ", ")}. A running session blocks the move."

  defp count(n, word) when is_integer(n), do: "#{n} #{word}#{if word == "watch", do: es(n), else: plural(n)}"
  defp count(_n, word), do: count(0, word)

  defp es(1), do: ""
  defp es(_), do: "es"

  @doc "Why a plan may not run, in plain words."
  def blocker(b, plan \\ %{})
  def blocker("same_topic", _p), do: "A topic cannot merge into itself."
  def blocker("target_archived", p), do: "#{p["into_name"] || "That topic"} is archived: unarchive it first."

  def blocker("live_sessions_in_source", p),
    do: "Sessions still running here: #{Enum.join(p["live_sessions"] || [], ", ")}. Stop or complete them first."

  def blocker("no_folder", _p), do: "This topic has no folder to move."
  def blocker("same_folder", _p), do: "That is the folder it is in now."
  def blocker("target_not_absolute", _p), do: "The destination must be a full path."
  def blocker("target_exists", p), do: "A file is at #{short(p["to"])}, not a folder: pick another path."
  def blocker("cross_filesystem", _p), do: "That folder is on another disk; the move only works on the same disk."

  def blocker("target_inside_source", _p), do: "That is inside the topic's own folder."

  def blocker("live_sessions", p) do
    "These sessions are open: #{Enum.join(p["live_sessions"] || [], ", ")}. Moving the folder under them needs " <>
      "them stopped first. Or pick a folder that already exists: the topic then uses it and nothing moves."
  end

  def blocker(b, _p), do: "Blocked: #{String.replace(to_string(b), "_", " ")}."

  @doc "The Needs access block of a move whose destination lies outside the topic's write access."
  def needs_access(n, plan \\ nil)

  def needs_access(%{"dir" => dir} = n, %{"op" => "use_folder"}) do
    "Needs access: write to #{short(dir)}, not granted to this topic. Using it sends one access card to #{who(n)} " <>
      "and switches after approval. If it is declined, nothing changes."
  end

  def needs_access(%{"dir" => dir} = n, _plan) do
    who = who(n)

    "Needs access: write to #{short(dir)}, not granted to this topic. The move sends one access card to #{who} " <>
      "and runs after approval. If it is declined, nothing moves."
  end

  defp who(%{"route" => "manager"}), do: Polianka.Human.ui_sub("your manager (it is inside Lili's topic access)")
  defp who(_n), do: Polianka.Human.ui()

  @doc "A path with the home folder shown as ~."
  def short(nil), do: ""

  def short(path) do
    home = System.user_home() || "/"

    cond do
      home == "/" -> path
      path == home -> "~"
      String.starts_with?(path, home <> "/") -> "~" <> String.replace_prefix(path, home, "")
      true -> path
    end
  end

  @doc "The text cut around the first case-insensitive match of `q`: `[{text, marked?}]` for highlighting."
  def marks(text, q) do
    text = to_string(text)
    q = String.downcase(String.trim(to_string(q)))
    low = String.downcase(text)

    with true <- q != "" and byte_size(low) == byte_size(text),
         {at, len} <- :binary.match(low, q) do
      rest = at + len

      Enum.reject(
        [
          {binary_part(text, 0, at), false},
          {binary_part(text, at, len), true},
          {binary_part(text, rest, byte_size(text) - rest), false}
        ],
        &(elem(&1, 0) == "")
      )
    else
      _ -> [{text, false}]
    end
  end
end
