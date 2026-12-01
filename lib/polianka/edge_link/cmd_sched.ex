defmodule Polianka.EdgeLink.CmdSched do
  @moduledoc """
  Which queued edge command may start next. One pure function for both transports
  (`EdgeLink.Client` over the socket, `EdgeLink.Local` in the node), so they cannot drift apart.

  A command has one key:

    * `{:node, id, topic}` - it names a session (`node`, `session` or `args.session`). One command per
      node at a time, in arrival order. `topic` is the command's topic when it carries one.
    * `{:topic, t}` - no node but a topic (`topic_attach`, `close_topic`, `pause_all` ...). It runs
      beside the commands of every other topic. It waits for the earlier commands of its own topic,
      and later commands of its topic wait for it (a start comes after the attach before it).
    * `:global` - neither node nor topic. It waits for everything before it and holds back everything
      after it, as every node-less command did before topics had a key of their own.

  A running entry from before this module (a bare node id) is read as `{:node, id, :unknown}`: its
  topic is not known, so a topic command of any topic waits for it.
  """

  @type key :: {:node, String.t(), String.t() | nil | :unknown} | {:topic, String.t()} | :global

  @doc "The key of a command."
  @spec key(term()) :: key()
  def key(%{} = cmd) do
    topic = topic(cmd)

    case cmd["node"] || cmd["session"] || get_in(cmd, ["args", "session"]) do
      nil -> if is_binary(topic), do: {:topic, topic}, else: :global
      node -> {:node, node, topic}
    end
  end

  def key(_), do: :global

  @doc "A running key from any shape this module or the code before it kept."
  @spec norm(term()) :: key()
  def norm({:node, _, _} = k), do: k
  def norm({:topic, _} = k), do: k
  def norm(:global), do: :global
  def norm(node), do: {:node, node, :unknown}

  defp topic(%{} = cmd) do
    case cmd["topic"] || get_in(cmd, ["args", "topic"]) do
      t when is_binary(t) and t != "" -> t
      _ -> nil
    end
  end

  @doc """
  The first queued `{id, cmd}` that may start now, as `{item, key, rest_of_queue}`, or nil.
  `running` holds the keys of the commands running; at most `max` run at once.
  """
  @spec next([{term(), term()}], [term()], pos_integer()) :: {{term(), term()}, key(), [{term(), term()}]} | nil
  def next(queue, running, max) do
    pick(queue, Enum.map(running, &norm/1), max, [], [])
  end

  defp pick([], _running, _max, _skipped, _skipped_keys), do: nil
  defp pick(_q, running, max, _skipped, _skipped_keys) when length(running) >= max, do: nil

  defp pick([{_id, cmd} = item | rest], running, max, skipped, skipped_keys) do
    key = key(cmd)

    if blocked?(key, running, skipped_keys),
      do: pick(rest, running, max, [item | skipped], [key | skipped_keys]),
      else: {item, key, Enum.reverse(skipped) ++ rest}
  end

  # the candidate against what runs and against the earlier queued commands that could not start
  defp blocked?(key, running, skipped_keys) do
    :global in running or :global in skipped_keys or
      (key == :global and (running != [] or skipped_keys != [])) or
      Enum.any?(running, &clash?(key, &1, :running)) or
      Enum.any?(skipped_keys, &clash?(key, &1, :queued))
  end

  # the same node always clashes
  defp clash?({:node, id, _}, {:node, id, _}, _), do: true
  # a node command with a topic comes after the topic command of that topic before it
  defp clash?({:node, _, t}, {:topic, t}, _) when is_binary(t), do: true
  # a topic command waits for the commands of its topic before it: queued ones (their topic is known), and running
  # ones too (a running entry of the old shape has no topic: it counts for every topic)
  defp clash?({:topic, t}, {:node, _, t}, _), do: true
  defp clash?({:topic, _}, {:node, _, :unknown}, :running), do: true
  defp clash?({:topic, t}, {:topic, t}, _), do: true
  defp clash?(_, _, _), do: false
end
