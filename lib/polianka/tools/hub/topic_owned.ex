defmodule Polianka.Tools.Hub.TopicOwned do
  @moduledoc """
  Topic-owned access: a session of a topic never asks for what the topic already owns.

  The topic's own record is its folder, its approved project roots and the folders of the topic grants
  recorded for it (`write` and `data_write` entries). `routine/5` says whether an access request is
  inside that record: writes and `data_write` paths under it (git internals only with commit), nothing
  else (no network widening, no jobs). Such a request is granted at once, with no card and no manager
  step; the grant is still recorded by the caller as an `approval.delegated` row. A request that names the
  hard floor (`Polianka.Broker.Floor`) is never inside the record, whatever the record says.
  """
  alias Polianka.Projection.Db
  alias Polianka.ProjectRoots

  @doc """
  `{:ok, why}` when the request `add` is inside the topic's record, else `{:error, why}`.
  `roots` and `base` are the topic's project roots and folder (`AccessRequests.topic_roots/1`).
  """
  def routine(add, ctx, roots, base, opts \\ []) do
    record = record(ctx, roots, base)

    with nil <- Polianka.Broker.Floor.access_refusal(%{"op" => "request", "add" => add}),
         :ok <- data_inside(List.wrap(add["data_write"]), record, base),
         {:ok, _} <- ProjectRoots.routine_add(Map.put(add, "data_write", []), record, base, opts) do
      {:ok, "inside the topic's own record (#{Enum.join(record, ", ")})"}
    else
      {:error, _} = e -> e
      floor when is_binary(floor) -> {:error, floor}
    end
  end

  @doc "The folders the topic owns: its folder, project roots and topic-grant write folders."
  def record(ctx, roots, base) do
    folder = with f when is_binary(f) <- base, {:ok, p} <- ProjectRoots.validate(f), do: [p], else: (_ -> [])
    Enum.uniq(roots ++ folder ++ grant_dirs(ctx))
  end

  defp data_inside(paths, record, base) do
    case Enum.reject(paths, &ProjectRoots.rooted?(ProjectRoots.glob_dir(&1, base), record, base, true)) do
      [] -> :ok
      [bad | _] -> {:error, "#{bad} is outside the topic's own record"}
    end
  end

  # the folders of the topic's open topic grants (core grants table), where they are valid roots
  defp grant_dirs(ctx) do
    ctx.proj
    |> Db.where(
      "grants",
      &(&1["topic"] == ctx.topic and &1["state"] == "open" and to_string(&1["d12_class"]) == "access")
    )
    |> Enum.flat_map(fn g ->
      acc = get_in(g, ["scope", "access"]) || %{}
      List.wrap(acc["write"]) ++ List.wrap(acc["data_write"])
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&ProjectRoots.glob_dir(&1, nil))
    |> Enum.flat_map(fn
      nil -> []
      d -> valid_dir(d)
    end)
    |> Enum.uniq()
  end

  defp valid_dir(d) do
    case ProjectRoots.validate(d) do
      {:ok, p} -> [p]
      _ -> []
    end
  end
end
