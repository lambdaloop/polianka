defmodule Polianka.CLI.TopicOps do
  @moduledoc """
  `polianka topic rename|preview|merge|move|undo|archive|unarchive`: rename, merge and move a topic's folder from a
  terminal. Every change that restructures a topic has a dry run (`preview`) that prints a plan and its hash, and
  the change itself only runs with that hash, so it applies exactly what was shown.

      topic preview merge <into> <from>      topic merge <into> <from> <hash>
      topic preview move <topic> <folder>    topic move <topic> <folder> <hash>
      topic preview rename-undo <topic>      topic undo rename <topic> <hash>
      topic undo merge <into> <from>         topic undo move <topic>
      topic rename <topic> <name>            topic archive <topic> | topic unarchive <topic>

  The calls go through the web actions module (`:test_web_actions`), the same code the topic menu uses.
  """

  @verbs ~w(preview merge move undo rename archive unarchive)

  @doc "True for the argv tails this module handles."
  def handles?([verb | _]) when verb in @verbs, do: true
  def handles?(_), do: false

  @doc "Run one command. `{:print, text}` or `{:error, text}`."
  def run(args, cwd \\ nil), do: args |> absolute(cwd) |> call(Polianka.Config.get(:test_web_actions)) |> reply()

  # a folder typed relative to where the command was typed: the node that runs it has a different working directory
  defp absolute(["move", tid, to, hash], cwd) when is_binary(cwd), do: ["move", tid, Path.expand(to, cwd), hash]

  defp absolute(["preview", "move", tid, to], cwd) when is_binary(cwd),
    do: ["preview", "move", tid, Path.expand(to, cwd)]

  defp absolute(args, _cwd), do: args

  defp call(["preview", "merge", into, from], m), do: m.topic_merge_preview(into, from)
  defp call(["preview", "move", tid, to], m), do: m.topic_move_preview(tid, to)
  defp call(["preview", "rename-undo", tid], m), do: m.undo_rename_preview(tid)
  defp call(["merge", into, from, hash], m), do: m.topic_merge(into, from, hash)
  defp call(["move", tid, to, hash], m), do: m.topic_move(tid, to, hash)
  defp call(["undo", "rename", tid, hash], m), do: m.undo_rename(tid, hash)
  defp call(["undo", "merge", into, from], m), do: m.topic_merge_undo(into, from)
  defp call(["undo", "move", tid], m), do: m.topic_move_undo(tid)
  defp call(["rename", tid, name], m), do: m.rename_topic(tid, name)
  defp call(["archive", tid], m), do: m.archive_topic(tid)
  defp call(["unarchive", tid], m), do: m.unarchive_topic(tid)
  defp call(_, _), do: :usage

  defp reply({:ok, res}), do: {:print, JSON.encode!(res)}
  defp reply(:usage), do: {:error, usage()}
  defp reply({:error, why}), do: {:error, "topic: " <> inspect(why)}

  def usage,
    do:
      "usage: polianka topic preview merge|move|rename-undo ... | merge <into> <from> <hash> | move <topic> <folder> <hash> | undo rename|merge|move ... | rename <topic> <name> | archive <topic> | unarchive <topic>"
end
