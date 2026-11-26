defmodule Polianka.Boundary.TaskFile do
  @moduledoc """
  Boundary parser for the topic's JSON files under `dev/topics/<t>/build/`: `build.json` (the spec
  gates) and `tasks.json` (the tasks per spec, current `specs` list or the older single-spec shape).
  A file that is missing, unreadable or of another shape reads as empty, and a refusal is counted
  (`parse_error:task_file:*`). Entries that are not maps are dropped, every `tasks` is a list of maps.
  """
  alias Polianka.Boundary.Parse

  @spec parse_build(term()) :: {:ok, [map()]} | {:error, term()}
  def parse_build(nil), do: {:ok, []}

  def parse_build(raw) do
    Parse.check(:task_file, raw, fn
      %{"gates" => g} when is_list(g) -> {:ok, maps(g)}
      %{} = m when not is_struct(m) -> {:ok, []}
      _ -> {:error, :not_a_map}
    end)
  end

  @spec parse_tasks(term()) :: {:ok, [map()]} | {:error, term()}
  def parse_tasks(nil), do: {:ok, []}

  def parse_tasks(raw) do
    Parse.check(:task_file, raw, fn
      %{"specs" => s} when is_list(s) ->
        {:ok, s |> maps() |> Enum.map(&spec/1)}

      %{"spec_path" => sp} = m when not is_struct(m) ->
        {:ok, [spec(%{"spec_path" => sp, "spec_sha" => m["spec_sha"], "tasks" => m["tasks"]})]}

      %{} = m when not is_struct(m) ->
        {:ok, []}

      _ ->
        {:error, :not_a_map}
    end)
  end

  defp spec(%{"tasks" => t} = s) when is_list(t), do: %{s | "tasks" => maps(t)}
  defp spec(s), do: Map.put(s, "tasks", [])

  defp maps(l), do: Enum.filter(l, &(is_map(&1) and not is_struct(&1)))
end
