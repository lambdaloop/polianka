defmodule Polianka.Tools.Hub.MoveCards do
  @moduledoc """
  Manager checks for a folder-move card (the web Move browser's "Request access & move", access op
  `topic_move`). The manager may allow it only when the card was routed to it (its destination folder
  lies inside Lili's topic grant) and still does; declining is always within bounds. Every other move
  card stays on Lili's list, and the manager is not woken for it.
  """

  alias Polianka.Projection.Db

  @doc "`:ok` when the manager may answer `opt` on the move card (`ctx`: the tool ctx, `proj` and `topic`), else `{:error, why}`."
  def check(ask, opt, ctx) do
    acc = ask["access"] || %{}

    cond do
      acc["route"] != "manager" -> {:error, "this folder move is outside Lili's topic access: she answers that card"}
      ask["status"] != "open" -> {:error, "that card is not open"}
      opt in ~w(deny cancel reject) -> :ok
      opt != "allow" -> {:error, "on a folder move card the manager may answer allow or deny"}
      acc["topic"] == ctx.topic and covered?(acc["dir"], ctx) -> :ok
      true -> {:error, "that folder is not inside Lili's topic access any more: leave it on her list"}
    end
  end

  @doc "True for a move card only Lili answers (not routed to the manager)."
  def lili_only?(ask) do
    acc = if is_map(ask["access"]), do: ask["access"], else: %{}
    acc["op"] == "topic_move" and acc["route"] != "manager"
  end

  # the write globs of the topic's open access grants (core grants table, as the access request checks)
  defp covered?(dir, ctx) do
    writes =
      ctx.proj
      |> Db.where(
        "grants",
        &(&1["topic"] == ctx.topic and &1["state"] == "open" and to_string(&1["d12_class"]) == "access")
      )
      |> Enum.flat_map(&List.wrap(get_in(&1, ["scope", "access", "write"])))

    is_binary(dir) and Polianka.Topic.Ops.move_access(dir, [], writes) == :manager
  end
end
