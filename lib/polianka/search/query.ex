defmodule Polianka.Search.Query do
  @moduledoc """
  Query parsing and FTS5 expressions, ported from the hub's `search.parse/_fts_expr`.
  Supports words, `"exact phrase"`, `-exclude`, `word*` prefix and the operators
  `kind:a,b`, `by:me|agent|human`, `status:x`, `before:iso`, `after:iso`.
  """

  @token ~r/(-?)"([^"]+)"|(-?)(\S+)/u
  @ops ~w(kind by in status before after)

  def parse(q) do
    init = %{terms: [], neg: [], kinds: [], author: nil, in: nil, status: nil, before: nil, after: nil}

    @token
    |> Regex.scan(q || "", capture: :all_but_first)
    |> Enum.reduce(init, fn
      [n, phrase | _], acc when phrase != "" -> add(acc, n == "-", {:phrase, phrase})
      [_, _, n, tok], acc -> token(acc, n == "-", tok)
      _, acc -> acc
    end)
    |> Map.update!(:terms, &Enum.reverse/1)
    |> Map.update!(:neg, &Enum.reverse/1)
  end

  defp token(acc, neg, tok) do
    case String.split(tok, ":", parts: 2) do
      [k, v] when k in @ops and v != "" ->
        case k do
          "kind" -> %{acc | kinds: acc.kinds ++ String.split(v, ",", trim: true)}
          "by" -> %{acc | author: if(v == "me", do: "human", else: v)}
          k -> Map.put(acc, String.to_existing_atom(k), v)
        end

      _ ->
        add(acc, neg, {:word, tok})
    end
  end

  defp add(acc, true, t), do: %{acc | neg: [t | acc.neg]}
  defp add(acc, false, t), do: %{acc | terms: [t | acc.terms]}

  def fts_expr(terms, neg, prefix_ok \\ true) do
    q = fn
      {:phrase, t} ->
        ~s("#{String.replace(t, "\"", "\"\"")}")

      {:word, t} ->
        core = t |> String.trim_trailing("*") |> String.replace("\"", "\"\"")
        ~s("#{core}") <> if(prefix_ok and String.ends_with?(t, "*"), do: "*", else: "")
    end

    pos = Enum.map_join(terms, " AND ", q)
    Enum.reduce(neg, pos, fn t, acc -> acc <> " NOT " <> q.(t) end)
  end

  @doc "Terms usable by the trigram index (>= 3 chars, no prefix star)."
  def tri_terms(terms) do
    for {k, t} <- terms, t = String.trim_trailing(t, "*"), String.length(t) >= 3, do: {k, t}
  end

  def idish?(terms), do: Enum.any?(terms, fn {_, t} -> t =~ ~r/[\d\/_]/ end)
end
