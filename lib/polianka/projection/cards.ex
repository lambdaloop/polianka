defmodule Polianka.Projection.Cards do
  @moduledoc """
  Reducer for `session_cards`: one row per session, folded from the `card.*` events the card tools
  (`hub_brief`, `hub_approach`, `hub_picture`, `hub_choice`) and Lili's table actions write.
  Every fold keeps history: earlier briefs (with who changed them and why), approach switches
  (was / now / why / when), earlier pictures, and each choice with Lili's pick.
  """
  alias Polianka.Projection.Db

  @t "session_cards"
  @keep 20
  @approach ~w(trying how ruled_out next)

  def brief_set(st, ev) do
    with_row(st, ev, fn row, p ->
      entry = %{"text" => p["text"], "why" => p["why"], "by" => p["by"] || "agent", "at" => ev["ts"]}
      %{row | "brief" => p["text"], "briefs" => keep([entry | row["briefs"] || []])}
    end)
  end

  def approach_set(st, ev) do
    with_row(st, ev, fn row, p ->
      set = for k <- @approach, is_binary(p[k]), into: %{}, do: {k, p[k]}
      %{row | "approach" => Map.merge(row["approach"] || %{}, set)}
    end)
  end

  def approach_switched(st, ev) do
    with_row(st, ev, fn row, p ->
      sw = %{"was" => p["was"], "now" => p["now"], "why" => p["why"], "at" => ev["ts"]}
      %{row | "switches" => keep([sw | row["switches"] || []])}
    end)
  end

  def picture_set(st, ev) do
    with_row(st, ev, fn row, p ->
      pic = %{"blob" => p["blob"], "caption" => p["caption"], "mime" => p["mime"], "at" => ev["ts"]}
      old = if row["picture"], do: [row["picture"] | row["pictures"] || []], else: row["pictures"] || []
      %{row | "picture" => pic, "pictures" => keep(old)}
    end)
  end

  def choice_added(st, ev) do
    with_row(st, ev, fn row, p ->
      c = %{
        "cid" => p["cid"],
        "text" => p["text"],
        "options" => p["options"] || [],
        "chosen" => p["chosen"],
        "why" => p["why"],
        "at" => ev["ts"],
        "picked" => nil
      }

      rest = Enum.reject(row["choices"] || [], &(&1["cid"] == p["cid"]))
      %{row | "choices" => keep([c | rest])}
    end)
  end

  def choice_picked(st, ev) do
    with_row(st, ev, fn row, p ->
      pick = %{"option" => p["option"], "by" => p["by"] || "lili", "at" => ev["ts"]}

      choices =
        Enum.map(row["choices"] || [], fn c ->
          if c["cid"] == p["cid"], do: Map.put(c, "picked", pick), else: c
        end)

      %{row | "choices" => choices}
    end)
  end

  @doc "Lili picked one version of a claim: the claim's newest version keeps the pick (`results.picked`)."
  def claim_picked(st, %{"payload" => %{"result" => rid, "v" => v} = p} = ev) when is_binary(rid) and is_integer(v) do
    if Db.exists?(st, "results", rid),
      do: Db.update(st, "results", rid, %{"picked" => %{"v" => v, "by" => p["by"] || "lili", "at" => ev["ts"]}}),
      else: st
  end

  def claim_picked(st, _ev), do: st

  def related_set(st, ev) do
    with_row(st, ev, fn row, p ->
      %{row | "related" => p["related"] |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.uniq()}
    end)
  end

  # a card.* event without a session id is ignored (the tools always set it)
  defp with_row(st, %{"payload" => %{"sid" => sid} = p} = ev, fun) when is_binary(sid) and sid != "" do
    row = Db.get(st, @t, sid) || Polianka.Projection.Schema.new_row(@t, %{"sid" => sid})
    row = %{fun.(row, p) | "topic" => row["topic"] || ev["topic"], "updated_at" => ev["ts"]}
    Db.replace(st, @t, row)
  end

  defp with_row(st, _ev, _fun), do: st

  defp keep(list), do: Enum.take(list, @keep)
end
