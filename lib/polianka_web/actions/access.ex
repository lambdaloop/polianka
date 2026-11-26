defmodule PoliankaWeb.Actions.Access do
  @moduledoc """
  D51 per-session Access specs (port of the Python hub's `access.py` `normalize/1` and `widens/2`):
  the editor and `PoliankaWeb.Actions.set_access/3` use them to fill defaults and to see whether a new spec
  widens the old one (a widening needs `confirm_widen`).
  """
  alias Polianka.Access.Policy

  @default Polianka.Access.blank()

  def default, do: @default

  @doc "What the session really has, for display: `Polianka.Access.of_row/1` of its row."
  def effective(row), do: Polianka.Access.of_row(row)

  @doc "Fill the defaults. Lists become non-empty stripped strings (deduplicated, order kept). Text is split on commas and newlines."
  @spec normalize(map | nil) :: map
  def normalize(a) do
    a = for {k, v} <- a || %{}, v != nil, into: %{}, do: {to_string(k), v}
    out = Map.merge(@default, a)

    out =
      Enum.reduce(~w(read write job_hosts data_write), out, fn k, acc ->
        v = acc[k]
        v = if is_binary(v), do: String.split(v, [",", "\n"]), else: List.wrap(v)
        Map.put(acc, k, v |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == "")) |> Enum.uniq())
      end)

    out =
      Enum.reduce(~w(commit jobs), out, fn k, acc ->
        v = acc[k]

        Map.put(
          acc,
          k,
          if(is_binary(v), do: String.downcase(String.trim(v)) in ~w(1 true on yes), else: v not in [nil, false, 0])
        )
      end)

    out = if Policy.level?(out["network"]), do: out, else: Map.put(out, "network", "off")

    case out["notes"] do
      nil ->
        out

      n ->
        Map.put(
          out,
          "notes",
          case String.trim(to_string(n)) do
            "" -> nil
            s -> s
          end
        )
    end
  end

  @doc "What `new` adds over `old` (empty: same or narrower), in the TS wording."
  @spec widens(map | nil, map | nil) :: [String.t()]
  def widens(old, new) do
    o = normalize(old)
    n = normalize(new)

    paths =
      for {k, label} <- [{"write", "writes"}, {"data_write", "data"}],
          extra = Enum.reject(n[k], &covered?(&1, o[k])),
          extra != [],
          do: "#{label}: #{Enum.join(extra, ", ")}"

    hosts = Enum.reject(n["job_hosts"], &(&1 in o["job_hosts"]))

    paths ++
      if(n["commit"] and not o["commit"], do: ["commits"], else: []) ++
      if(Policy.wider?(n["network"], o["network"]), do: ["network: #{n["network"]}"], else: []) ++
      if(n["jobs"] and not o["jobs"], do: ["jobs: on"], else: []) ++
      if(hosts != [], do: ["job hosts: #{Enum.join(hosts, ", ")}"], else: [])
  end

  @doc "An Access from a form field (JSON text) or a map, normalised. nil when it is neither."
  @spec arg(term) :: map | nil
  def arg(v) when is_binary(v) do
    case JSON.decode(v) do
      {:ok, %{} = m} -> normalize(m)
      _ -> nil
    end
  end

  def arg(%{} = v), do: normalize(v)
  def arg(_), do: nil

  # R9: ".." is resolved before the prefix test; a path that climbs out of the root is never covered
  defp covered?(path, roots) do
    case if(Polianka.PathSafe.dotdot?(path), do: Polianka.Tools.Hub.SpawnPlan.norm_path(path), else: {:ok, path}) do
      {:ok, p} -> covered1?(p, roots)
      :error -> false
    end
  end

  defp covered1?(path, roots) do
    p = String.trim_trailing(path, "/")

    Enum.any?(roots, fn r ->
      r2 = String.trim_trailing(r, "/")
      base = if String.ends_with?(r2, "/**"), do: String.slice(r2, 0..-4//1)

      p == r2 or glob?(p, r2) or glob?(p <> "/x", r2) or
        (base != nil and (p == base or String.starts_with?(p, base <> "/"))) or
        (not String.contains?(r2, ["*", "?", "["]) and String.starts_with?(p, r2 <> "/"))
    end)
  end

  # fnmatchcase: `*` and `?` match any character including `/`, `[...]` a class
  defp glob?(s, pat) do
    rx =
      pat
      |> String.graphemes()
      |> Enum.map_join(fn
        "*" -> ".*"
        "?" -> "."
        "[" -> "["
        "]" -> "]"
        c -> Regex.escape(c)
      end)

    case Regex.compile("\\A" <> rx <> "\\z", "s") do
      {:ok, re} -> Regex.match?(re, s)
      _ -> false
    end
  end
end
