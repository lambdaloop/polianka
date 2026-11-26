defmodule Polianka.Watches.Restore do
  @moduledoc """
  The wake items a Hub gets back from older shapes: held wakes of a pre-queue projection row, outbox rows
  still queued or held (re-sent after a restart), and the retry/held state of a pre-queue Hub (code_change).
  Pure: each function returns `[{owner, items}]` for the Hub to batch again.
  """
  alias Polianka.Watches.Core

  @doc "Held wakes kept on projection rows of the pre-queue shape (`legacy: true`, the row copy is cleared at flush)."
  def held(rows, t) do
    for row <- rows, [_ | _] = hw <- [Core.held_rows(row)] do
      w = Core.from_row(row, t)

      {w["owner"],
       Enum.map(hw, &%{id: w["id"], kind: &1["kind"], text: &1["digest"], w: w, at: &1["at"], legacy: true})}
    end
  end

  @doc "Outbox wake rows not yet delivered and not already batched or open, grouped by owner."
  def outbox(st, rows, wake_rows, t) do
    by_id = Map.new(rows, &{&1["id"], &1})

    known =
      MapSet.new(
        Enum.flat_map(Map.values(st.wake_buf), & &1.items) ++ Enum.flat_map(Map.values(st.wakes), & &1.items),
        &key/1
      )

    wake_rows
    |> Enum.filter(&unsent?(&1, known))
    |> Enum.sort_by(&(&1["at"] || ""))
    |> Enum.group_by(& &1["owner"])
    |> Enum.map(fn {owner, ws} -> {owner, Enum.map(ws, &item(st, by_id, owner, &1, t))} end)
  end

  defp unsent?(r, known),
    do: r["state"] in ["queued", "held"] and is_binary(r["id"]) and not MapSet.member?(known, r["id"])

  defp item(st, by_id, owner, r, t) do
    w =
      Core.from_row(
        by_id[r["watch"]] || %{"id" => r["watch"], "name" => r["watch"], "owner" => owner, "state" => "done"},
        t
      )

    w = Map.put(w, "owner", owner)
    %{id: w["id"], kind: r["kind"], text: text(st, w, r, owner, t), w: w, at: r["at"], wid: r["id"]}
  end

  defp text(st, w, r, owner, t) do
    fallback =
      "[polianka watch] #{w["name"]} — #{String.upcase(to_string(r["kind"]))} (#{w["id"]})\nDigest:\n#{r["digest"]}"

    Polianka.Safe.run(
      :watch_wake_text,
      fn ->
        Core.wake_text(
          w,
          r["kind"],
          r["digest"] || "",
          nil,
          st.guards[w["spec"]["guard"]],
          t,
          st.cfg.owner_name.(owner)
        )
      end,
      fallback
    )
  end

  @doc "Pre-queue Hub state (v2): `{state without the old keys, [{owner, items}]}` for pending, retrying and task wakes."
  def moved(st) do
    pending =
      Enum.map(Map.get(st, :pending, %{}), fn {o, is} ->
        {o, Enum.map(is, &if(outbox?(&1), do: &1, else: Map.put(&1, :legacy, true)))}
      end)

    retrying = for {_, %{owner: o, items: is}} <- Map.get(st, :retrying, %{}), do: {o, is}
    {cmds, tasks} = Enum.split_with(st.wakes, fn {_, wk} -> wk[:cmd] end)
    # wakes already in the queue keep reporting to this process; those of a task that is gone are batched again
    kept = Map.new(cmds, fn {id, wk} -> {id, Map.take(wk, [:owner, :items])} end)

    {%{Map.drop(st, [:pending, :retrying, :tsup]) | wakes: kept},
     pending ++ retrying ++ for({_, wk} <- tasks, do: {wk.owner, wk.items})}
  end

  def key(%{wid: k}) when is_binary(k), do: k
  def key(i), do: {i.id, i.kind, i[:at]}

  def outbox?(i), do: is_binary(i[:wid])
end
