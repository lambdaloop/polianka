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

  # providers whose models are never OpenRouter ids (a typo under them is an error, not a pass-through)
  @direct ~w(anthropic claude openai google gemini copilot cursor bedrock antigravity jcode)

  @doc """
  `resolve/3`, and when the catalog does not list the model: an OpenRouter id (`openrouter/vendor/model`,
  `openrouter:vendor/model` or `vendor/model`) is `{:ok, %{"provider" => "openrouter", "id" => id}, thinking}` and
  a model of one of the user's provider profiles (`basalt-local/muse-glimmer`) is `{:ok, %{"provider" => profile,
  "id" => id}, thinking}`, so
  jcode resolves it the way its own `/model` does and refuses it loudly if it cannot run it; anything else is
  `{:error, unknown_model/2}`.
  """
  def resolve_ref(text, models, prefer \\ nil) do
    case resolve(text, models, prefer) do
      {:ok, _, _} = ok ->
        ok

      {:error, _} ->
        {base, thinking} = split_thinking(String.trim(to_string(text || "")))

        case {profile_ref(base), openrouter_id(base, models)} do
          {{p, id}, _} -> {:ok, %{"provider" => p, "id" => id}, thinking}
          {nil, nil} -> {:error, unknown_model(text, models)}
          {nil, id} -> {:ok, %{"provider" => "openrouter", "id" => id}, thinking}
        end
    end
  end

  # a model of one of Lili's own provider profiles (`basalt-local/muse-glimmer`): jcode routes it by the profile
  defp profile_ref(base) do
    case Regex.run(~r{^([A-Za-z0-9][\w.-]*)[/:](.+)$}, base) do
      [_, p, id] -> if Polianka.Jcode.Catalog.profile?(p), do: {p, id}
      _ -> nil
    end
  end

  defp openrouter_id(base, models) do
    listed = models |> List.wrap() |> Enum.filter(&is_map/1) |> Enum.map(&String.downcase(to_string(&1["provider"])))

    case Regex.run(~r{^([A-Za-z0-9][\w.-]*)([/:])([\w.:/-]+)$}, base) do
      [_, p, sep, id] ->
        p = String.downcase(p)

        cond do
          # "openrouter/vendor/model" or "openrouter:vendor/model"; "openrouter/owl-alpha" is itself an id
          p == "openrouter" and String.contains?(id, "/") -> id
          p == "openrouter" and sep == "/" -> base
          sep == ":" or p in @direct or p in listed -> nil
          true -> base
        end

      _ ->
        nil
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

        _ ->
          {models, q}
      end

    hits =
      Enum.filter(
        pool,
        &(String.contains?(String.downcase(&1["id"]), frag) or
            String.contains?(String.downcase(to_string(&1["name"] || "")), frag))
      )

    if hits == [] do
      {:error, ~s(no available model matches "#{base}")}
    else
      aliases = Enum.reject(hits, &dated?(&1["id"]))
      best = if(aliases != [], do: aliases, else: hits) |> Enum.sort_by(&natural(&1["id"]), :desc)
      top = Enum.filter(best, &(&1["id"] == hd(best)["id"]))
      {:ok, pick.(top), thinking}
    end
  end

  # numeric-aware sort key (localeCompare numeric)
  defp natural(id),
    do:
      Regex.split(~r/(\d+)/, id, include_captures: true, trim: true)
      |> Enum.map(
        &case Integer.parse(&1) do
          {n, ""} -> {0, n}
          _ -> {1, &1}
        end
      )

  @doc "The compact list \"provider: id, id · provider2: …\" (dated ids dropped when an alias exists)."
  def summary(models, max \\ 30) do
    models =
      Enum.filter(models || [], &(is_map(&1) and is_binary(&1["id"]))) |> Enum.uniq_by(&{&1["provider"], &1["id"]})

    keep =
      Enum.reject(models, fn m ->
        dated?(m["id"]) and
          Enum.any?(
            models,
            &(&1["provider"] == m["provider"] and &1["id"] != m["id"] and String.starts_with?(m["id"], &1["id"] <> "-"))
          )
      end)

    if keep == [] do
      "(none reported)"
    else
      shown = Enum.take(keep, max)

      body =
        shown
        |> Enum.chunk_by(& &1["provider"])
        |> Enum.map_join(" · ", fn [m | _] = g -> "#{m["provider"]}: " <> Enum.map_join(g, ", ", & &1["id"]) end)

      if length(keep) > max, do: body <> " … +#{length(keep) - max} more", else: body
    end
  end

  @doc "The thinking levels jcode accepts."
  def thinking_levels, do: @thinking

  @doc "The refusal for a thinking level outside `thinking_levels/0`."
  def unknown_thinking(level), do: ~s(unknown thinking level "#{level}"; valid: #{Enum.join(@thinking, ", ")})

  @doc "The refusal for a model that does not resolve: the name, the close ids, and the valid list."
  def unknown_model(text, models) do
    {base, _} = split_thinking(String.trim(to_string(text || "")))
    rows = Enum.filter(models || [], &(is_map(&1) and is_binary(&1["id"])))

    close =
      rows
      |> Enum.uniq_by(& &1["id"])
      |> Enum.map(fn m -> {close_score(base, m["id"]), m["id"]} end)
      |> Enum.filter(fn {score, _} -> score >= 0.8 end)
      |> Enum.sort_by(fn {score, _} -> score end, :desc)
      |> Enum.take(3)
      |> Enum.map(fn {_, id} -> ~s("#{id}") end)

    hint = if close == [], do: "", else: "; did you mean #{Enum.join(close, ", ")}?"
    ~s(unknown model "#{base}"#{hint}; valid: #{summary(rows, 40)})
  end

  # similarity to a whole id or to one of its dash-separated parts ("sonet" is close to "sonnet")
  defp close_score(q, id) do
    id = String.downcase(id)
    q = String.downcase(q)
    [id | String.split(id, "-")] |> Enum.map(&String.jaro_distance(q, &1)) |> Enum.max()
  end
end
