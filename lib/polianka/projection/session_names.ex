defmodule Polianka.Projection.SessionNames do
  @moduledoc """
  Rules for renaming a session (Lili's menu and the manager's `hub_session{op: "rename"}`): the slug, and the
  check that a new name is free in its topic. Pure: callers pass the topic's `sessions` rows and its
  `session_names` rows (old names stay reserved, so an old name in flight still reaches its session).
  """

  @max 64
  @reserved ~w(manager parent)

  @doc "Slug like spawn names: trimmed, lower case, spaces to `-`, only `[a-z0-9._-]`, max 64, no leading dot."
  @spec slug(term) :: String.t()
  def slug(name) when is_binary(name) do
    name
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/\s+/u, "-")
    |> String.replace(~r/[^a-z0-9._-]/, "")
    |> String.replace(~r/\.{2,}/, ".")
    |> String.trim_leading(".")
    |> String.slice(0, @max)
  end

  def slug(_), do: ""

  @doc """
  `{:ok, slug}` when `sid` may take `name` in its topic, else `{:error, :empty_name | :bad_name | :unchanged |
  {:name_taken, other_sid}}`. `sessions` and `names` are the topic's rows (`sessions`, `session_names`).
  """
  @spec check([map], [map], String.t(), term) :: {:ok, String.t()} | {:error, term}
  def check(sessions, names, sid, name) do
    raw = if is_binary(name), do: String.trim(name), else: ""
    s = slug(raw)
    cur = Enum.find(sessions, &(&1["id"] == sid))

    cond do
      raw == "" -> {:error, :empty_name}
      s == "" or s in @reserved or not Polianka.PathSafe.valid_name?(s) -> {:error, :bad_name}
      cur != nil and cur["name"] == s -> {:error, :unchanged}
      other = holder(sessions, names, sid, s) -> {:error, {:name_taken, other}}
      true -> {:ok, s}
    end
  end

  defp holder(sessions, names, sid, s) do
    live = Enum.find(sessions, &(&1["id"] != sid and &1["name"] == s and not deleted?(&1)))
    old = Enum.find(names, &(&1["sid"] != sid and s in (&1["old_names"] || [])))

    cond do
      live -> live["id"]
      old -> old["sid"]
      true -> nil
    end
  end

  defp deleted?(r), do: r["status"] in ["deleted"] or r["deleted"] in [1, true]

  @doc """
  The name a rename (`{:rename, name}`) or an undo (`:undo`) of session `sid` goes to: `{:ok, name, undo_of}`, where
  `undo_of` is the id of the rename being undone (nil for a rename), or the `check/4` error (`:nothing_to_undo`).
  """
  @spec target({:rename, term} | :undo, [map], [map], String.t()) ::
          {:ok, String.t(), String.t() | nil} | {:error, term}
  def target({:rename, name}, sessions, names, sid) do
    with {:ok, n} <- check(sessions, names, sid, name), do: {:ok, n, nil}
  end

  def target(:undo, sessions, names, sid) do
    case last(Enum.find(names, &(&1["sid"] == sid))) do
      nil -> {:error, :nothing_to_undo}
      h -> with {:ok, n} <- check(sessions, names, sid, h["from"]), do: {:ok, n, h["id"]}
    end
  end

  @doc ~s(The newest rename of a `session_names` row that is not undone: `%{"from", "to", "id"}` or nil.)
  @spec last(map | nil) :: map | nil
  def last(nil), do: nil

  def last(row) do
    hist = row["history"] || []
    undone = for h <- hist, is_binary(h["undo_of"]), into: MapSet.new(), do: h["undo_of"]
    Enum.find(hist, &(not is_binary(&1["undo_of"]) and not MapSet.member?(undone, &1["id"])))
  end

  @doc "Readable text for a rename error (the menu and the tool reply)."
  @spec error_text(term) :: String.t()
  def error_text(:empty_name), do: "Type a name."

  def error_text(:bad_name),
    do: "Use letters, digits, dots, dashes or underscores (max #{@max}); not manager or parent."

  def error_text(:unchanged), do: "That is already its name."
  def error_text({:name_taken, _}), do: "Another session in this topic has or had that name."
  def error_text(:nothing_to_undo), do: "No rename to undo."
  def error_text(:not_found), do: "Session not found."
  def error_text(:root), do: "The manager's name is the topic name: rename the topic."
  def error_text(r) when is_binary(r), do: r
  def error_text(r), do: inspect(r)
end
