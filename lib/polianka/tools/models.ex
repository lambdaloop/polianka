defmodule Polianka.Tools.Models do
  @moduledoc """
  Model reference resolution for hub_spawn (port of TS ext/src/models.ts resolveModel and
  modelsSummary). A model is `%{"provider", "id"}` (optionally `"name"`); a reference is
  `provider/id`, an id, or a case-insensitive fragment, optionally with a `:thinking` suffix.
  """

  @thinking ~w(off minimal low medium high xhigh)

  defp dated?(id), do: Regex.match?(~r/-\d{8}$/, id) and not String.ends_with?(id, "-latest")

  defp split_thinking(t) do
    case Regex.run(~r/^(.*):([a-z]+)$/, t) do
      [_, base, l] when l in @thinking -> {base, l}
      _ -> {t, nil}
    end
  end

  @doc "`{:ok, model, thinking | nil}` or `{:error, why}` (TS resolveModel)."
  def resolve(text, models, prefer \\ nil) do
    {base, thinking} = split_thinking(String.trim(to_string(text || "")))
    q = String.downcase(base)
    models = Enum.filter(models || [], &(is_map(&1) and is_binary(&1["id"])))
    pick = fn c -> Enum.find(c, &(&1["provider"] == prefer)) || hd(c) end
    exact = Enum.filter(models, &(String.downcase("#{&1["provider"]}/#{&1["id"]}") == q))
    by_id = Enum.filter(models, &(String.downcase(&1["id"]) == q))

    cond do
      q == "" -> {:error, "empty model name"}
      exact != [] -> {:ok, hd(exact), thinking}
      by_id != [] -> {:ok, pick.(by_id), thinking}
      true -> fuzzy(models, q, base, thinking, pick)
    end
  end

  defp fuzzy(models, q, base, thinking, pick) do
    {pool, frag} =
      case String.split(q, "/", parts: 2) do
        [p, f] when p != "" ->
          case Enum.filter(models, &(String.downcase(to_string(&1["provider"])) == p)) do
            [] -> {models, q}
            prov -> {prov, f}
          end
        _ -> {models, q}
      end
    hits = Enum.filter(pool, &(String.contains?(String.downcase(&1["id"]), frag) or String.contains?(String.downcase(to_string(&1["name"] || "")), frag)))
    if hits == [] do
      {:error, ~s(no available model matches "#{base}")}
    else
      aliases = Enum.reject(hits, &dated?(&1["id"]))
      best = (if aliases != [], do: aliases, else: hits) |> Enum.sort_by(&natural(&1["id"]), :desc)
      top = Enum.filter(best, &(&1["id"] == hd(best)["id"]))
      {:ok, pick.(top), thinking}
    end
  end

  # numeric-aware sort key (localeCompare numeric)
  defp natural(id), do: Regex.split(~r/(\d+)/, id, include_captures: true, trim: true) |> Enum.map(&(case Integer.parse(&1) do {n, ""} -> {0, n}; _ -> {1, &1} end))

  @doc "The compact list \"provider: id, id · provider2: …\" (dated ids dropped when an alias exists)."
  def summary(models, max \\ 30) do
    models = Enum.filter(models || [], &(is_map(&1) and is_binary(&1["id"]))) |> Enum.uniq_by(&{&1["provider"], &1["id"]})
    keep = Enum.reject(models, fn m -> dated?(m["id"]) and Enum.any?(models, &(&1["provider"] == m["provider"] and &1["id"] != m["id"] and String.starts_with?(m["id"], &1["id"] <> "-"))) end)
    if keep == [] do
      "(none reported)"
    else
      shown = Enum.take(keep, max)
      body = shown |> Enum.chunk_by(& &1["provider"]) |> Enum.map_join(" · ", fn [m | _] = g -> "#{m["provider"]}: " <> Enum.map_join(g, ", ", & &1["id"]) end)
      if length(keep) > max, do: body <> " … +#{length(keep) - max} more", else: body
    end
  end
end
