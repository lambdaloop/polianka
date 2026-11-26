defmodule Polianka.Edge.Commands.Docs do
  @moduledoc "Pure part of the edit_doc / doc_get / revert_commit / transcript_pull family (step 10)."

  @doc "The session a doc command addresses: args.node, else the command's session."
  @spec session_id(map, String.t() | nil) :: String.t() | nil
  def session_id(c, sid), do: get_in(c, ["args", "node"]) || sid

  @doc "The topic of a doc command."
  @spec topic(map, map | nil) :: String.t() | nil
  def topic(c, s), do: c["topic"] || (s || %{})["topic"]

  @doc "cwd of the topic's manager or root session."
  @spec root_cwd(map, String.t() | nil) :: String.t() | nil
  def root_cwd(sessions, topic),
    do: Enum.find_value(Map.values(sessions), fn r -> r["topic"] == topic and r["role"] in ["manager", "root"] && r["cwd"] end)

  @doc "The repo a doc command works in: the edge's own, the topic root's cwd, or the session's cwd."
  @spec repo(keyword, String.t() | nil, map | nil) :: String.t() | nil
  def repo(opts, root_cwd, s), do: opts[:repo] || root_cwd || (s || %{})["cwd"]

  @doc "Normalizes the reply of a get_history call to `{:ok, messages}` or the error."
  @spec history_reply(term) :: {:ok, [term]} | term
  def history_reply({:ok, %{"messages" => ms}}), do: {:ok, ms}
  def history_reply({:ok, ms}) when is_list(ms), do: {:ok, ms}
  def history_reply({:ok, o}), do: {:ok, List.wrap(o["history"] || o[:messages])}
  def history_reply(e), do: e
end
