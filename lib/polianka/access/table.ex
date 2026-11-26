defmodule Polianka.Access.Table do
  @moduledoc """
  The topic's access table (access design Rule 2): one list of everything Lili has granted the
  topic, however it is stored. Project roots (topic settings), broker/action/jobs grants (the
  `grants` table) and the manager delegation are rows of one table with one meaning: allowed for
  this topic until revoked. A row says what is allowed, who allowed it, when, and how to revoke it.

  Storage is unchanged (existing approvals keep working untouched); this is the single read and
  revoke surface over it, used by the topic settings Access panel.

  A row: `%{kind, class, what, by, since, until, revoke}` with `kind` one of `:root`, `:grant`,
  `:delegation` and `revoke` the argument the matching revoke path needs (`root`: the path,
  `grant`: the policy id, `delegation`: nil). `until` is nil for everything except a delegation
  (a manager-authority switch, time-boxed on purpose).
  """

  @grant_classes %{
    "jobs" => "cluster jobs",
    "network" => "network",
    "upload" => "upload",
    "publish" => "publish",
    "data_delete" => "delete data",
    "access" => "access",
    "topic_action" => "deploy / actions",
    "project_action" => "deploy / actions",
    "write" => "write",
    "data_write" => "write data",
    "commit" => "commit"
  }

  @doc "All rows of the topic: roots first, then grants (newest first), then the delegation."
  def rows(settings, grants, now \\ DateTime.utc_now()) do
    roots(settings) ++ grant_rows(grants) ++ delegation(settings, now)
  end

  @doc "Human label of a grant class."
  def class_label(c), do: Map.get(@grant_classes, to_string(c), to_string(c))

  defp roots(settings) do
    for e <- List.wrap(settings["project_roots"]), is_map(e), e["by"] == "human", is_binary(e["path"]) do
      %{
        kind: :root,
        class: "write",
        what: e["path"] <> "/**",
        by: "human",
        since: e["at"],
        until: nil,
        revoke: e["path"]
      }
    end
  end

  defp grant_rows(grants) do
    for r <- List.wrap(grants), is_map(r), r["state"] == "open" do
      %{
        kind: :grant,
        class: class_label(r["d12_class"]),
        what: what(r),
        by: r["created_by"] || "human",
        since: r["created_at"],
        until: nil,
        revoke: r["policy_id"]
      }
    end
    |> Enum.sort_by(&to_string(&1.since), :desc)
  end

  defp what(r) do
    scope = r["scope"] || %{}

    cond do
      is_binary(scope["pattern"]) and scope["pattern"] != "" -> scope["pattern"]
      scope["actions"] == ["*"] -> "any action without a tap"
      is_list(scope["actions"]) -> Enum.join(scope["actions"], ", ")
      is_binary(r["allows"]) and r["allows"] != "" -> r["allows"]
      true -> class_label(r["d12_class"])
    end
  end

  defp delegation(settings, now) do
    with %{"until" => u} = d <- settings["delegation"],
         {:ok, t, _} <- DateTime.from_iso8601(to_string(u)),
         :gt <- DateTime.compare(t, now) do
      [
        %{
          kind: :delegation,
          class: "manager decides",
          what: Enum.join(List.wrap(d["classes"]), ", "),
          by: "human",
          since: d["at"],
          until: u,
          revoke: nil
        }
      ]
    else
      _ -> []
    end
  end
end
