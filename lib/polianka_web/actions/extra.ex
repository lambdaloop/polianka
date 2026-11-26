defmodule PoliankaWeb.Actions.Extra do
  @moduledoc "Hub actions added for parity (lane hub-session): archive all completed (TS archive.py archive_completed)."
  alias Polianka.Topic
  alias PoliankaWeb.Read

  @doc """
  Archive every completed, non-manager, not yet archived session of topic `tid` (TS archive_completed): one
  `session.archived` event per session (`bulk: true`). Returns `{:ok, %{"topic" => tid, "archived" => [ids]}}`.
  """
  @spec archive_completed(String.t(), keyword) :: {:ok, map} | {:error, term}
  def archive_completed(tid, opts \\ []) do
    t = Read.timeout(opts)

    with {:ok, rows} <- Read.table(tid, "sessions", opts) do
      todo =
        Enum.filter(
          rows,
          &(&1["status"] == "complete" and &1["is_root"] not in [true, 1] and &1["archived_at"] in [nil, ""])
        )

      evs =
        for s <- todo do
          %{
            "type" => "session.archived",
            "node" => s["id"],
            "takeaway" => "session #{s["name"] || s["id"]} archived",
            "payload" => %{"node" => s["id"], "topic" => tid, "actor" => "human", "via" => "web", "bulk" => true}
          }
        end

      res =
        if evs == [],
          do: {:ok, []},
          else:
            (try do
               Topic.append(tid, evs, t)
             catch
               :exit, e -> {:error, e}
             end)

      case res do
        {:ok, _} -> {:ok, %{"topic" => tid, "archived" => Enum.map(todo, & &1["id"])}}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  @doc "The message shown after `archive_completed/2` (TS wording)."
  def archived_text(%{"archived" => []}), do: "No completed sessions to archive"
  def archived_text(%{"archived" => l}), do: "Archived #{length(l)} completed session(s)"
end
