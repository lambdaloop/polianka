defmodule Polianka.Access.Envelope do
  @moduledoc """
  A topic's access envelope: the project roots Lili approved (`settings.project_roots`).

  One store: core's `topics.settings`, written by the `topic.settings_changed` event (the same
  event carries `project_roots` patches). The edge keeps two caches of it, both written here from
  that event's patch and never read for a decision on core:

    * the edge kv `topic_settings` (what the edge settings commands read back), and
    * `project_roots.json` (`Polianka.ProjectRoots`), which edge-side readers use.

  `paths/1` reads the envelope out of a settings map. Losing a cache loses nothing: it is rebuilt
  from the next `topic.settings_changed` of the topic.
  """
  alias Polianka.ApprovalMode
  alias Polianka.EdgeStore
  alias Polianka.ProjectRoots

  @doc "Approved root paths of a topic's settings."
  def paths(settings), do: ProjectRoots.paths(settings)

  @doc "`:ok` or `{:error, why}` for a `topic_settings` patch (topic required, known keys, valid roots)."
  def check(topic, patch, keys) do
    roots = patch["project_roots"]

    cond do
      not is_binary(topic) ->
        {:error, "topic required"}

      Map.has_key?(patch, "project_roots") and not valid_roots?(roots) ->
        {:error, "project_roots must be a list of {path, by, at} with valid absolute paths"}

      Map.has_key?(patch, "approval_mode") and not ApprovalMode.valid?(patch["approval_mode"]) ->
        {:error, "approval_mode must be one of #{Enum.join(ApprovalMode.modes(), ", ")}"}

      patch == %{} ->
        {:error, "patch needs one of #{Enum.join(keys, ", ")}"}

      true ->
        :ok
    end
  end

  defp valid_roots?(roots),
    do: is_list(roots) and Enum.all?(roots, &(is_map(&1) and match?({:ok, _}, ProjectRoots.validate(&1["path"]))))

  @doc "The edge kv row of one topic's settings (one row per topic: topics share the edge db)."
  def settings_key(topic), do: "topic_settings:" <> topic

  @doc "Write both edge caches for `topic` from the settings map `all` and the event `patch`."
  @spec cache(term, String.t(), map, map) :: :ok
  def cache(db, topic, all, patch) do
    :ok = EdgeStore.kv_put(db, settings_key(topic), Map.get(all, topic, %{}))
    if is_list(patch["project_roots"]), do: ProjectRoots.record(topic, patch["project_roots"])
    if ApprovalMode.valid?(patch["approval_mode"]), do: ApprovalMode.record(topic, patch["approval_mode"])
    :ok
  end
end
