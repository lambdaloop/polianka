defmodule Polianka.Edge.Runtime.NativeRoot do
  @moduledoc """
  A native folder topic's own folder is a project root from the moment the topic is created.

  `polianka topic open` in a folder is Lili choosing that folder for the topic, so it is recorded as her
  approved root (`topic_settings.project_roots`, by "human") when the manager spawn arrives. Without it the
  topic's first routine write inside its own folder had to wait for a card. A folder that cannot be a root
  (too wide, live state, missing) is logged and left out; the topic still opens.
  """
  require Logger

  alias Polianka.Edge.Commands.Access
  alias Polianka.ProjectRoots

  @doc "Record the folder of an explicit manager/root spawn `c` as the topic's project root. Returns the edge state."
  @spec register(map(), map()) :: map()
  def register(st, %{"explicit" => true, "role" => role, "cwd" => cwd, "topic" => topic} = c)
      when role in ["manager", "root"] and is_binary(cwd) and is_binary(topic) do
    case plan(st, topic, cwd) do
      {:ok, list} -> patch(st, c, topic, list)
      :known -> st
      {:error, why} -> skipped(st, topic, cwd, why)
    end
  end

  def register(st, _c), do: st

  @doc "The roots list after adding `cwd`, `:known` when it is already a root, or `{:error, why}`."
  @spec plan(map(), String.t(), String.t()) :: {:ok, list()} | :known | {:error, String.t()}
  def plan(st, topic, cwd) do
    cur = (Map.get(st, :topic_settings, %{})[topic] || %{})["project_roots"] || []

    with true <- File.dir?(cwd) || {:error, "#{cwd} is not a folder"},
         {:ok, path} <- ProjectRoots.validate(cwd) do
      if path in ProjectRoots.paths(%{"project_roots" => cur}),
        do: :known,
        else: ProjectRoots.add(cur, path, DateTime.to_iso8601(DateTime.utc_now()))
    end
  end

  defp patch(st, c, topic, list) do
    cmd = %{
      "op" => "topic_settings",
      "topic" => topic,
      "patch" => %{"project_roots" => list},
      "actor" => "human",
      "via" => "topic_open"
    }

    case Access.apply(cmd, st) do
      {%{"accepted" => false, "error" => e}, st} -> skipped(st, topic, c["cwd"], e)
      {_reply, st} -> st
    end
  end

  defp skipped(st, topic, cwd, reason) do
    Logger.warning("native topic #{topic}: its folder #{inspect(cwd)} is not registered as a project root: #{reason}")
    st
  end
end
