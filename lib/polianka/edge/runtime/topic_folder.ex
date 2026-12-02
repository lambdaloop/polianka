defmodule Polianka.Edge.Runtime.TopicFolder do
  @moduledoc """
  The project folder of a native folder topic (`polianka topic open` in a folder): its live manager's (or root's) cwd.

  A child of such a topic works in that folder, git checkout or not, so it never gets an empty scratch folder in
  place of the project. `Launch` asks here for the folder and for the session fields that carry it.
  """
  import Polianka.Edge.Runtime.Mirror, only: [rows: 1]

  @doc "The topic's project folder: its live manager's (or root's) cwd when that folder exists, else nil."
  def dir(st, topic) do
    Enum.find_value(rows(st), fn {_, m} ->
      if m["topic"] == topic and m["role"] in ["manager", "root"] and is_binary(m["cwd"]) and m["cwd"] != "" and
           m["status"] not in ["released", "stopped"] and File.dir?(m["cwd"]),
         do: m["cwd"]
    end)
  end

  @doc """
  The session with the folder carried on it (`repo`, and `folder_only` when it is not a git checkout), so every
  later launch step (sandbox root, git dirs, task card) resolves the same folder. Unchanged when `repo` is the
  repo the edge already launches with.
  """
  def carry(s, repo, o_repo) do
    if repo && repo != o_repo,
      do: s |> Map.put("repo", repo) |> Map.put("folder_only", not File.exists?(Path.join(repo, ".git"))),
      else: s
  end
end
