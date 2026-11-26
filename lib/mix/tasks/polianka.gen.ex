defmodule Mix.Tasks.Polianka.Gen do
  @shortdoc "Generate protocol codecs from priv/protocol/schemas (minus spec §4.2)"
  @moduledoc """
  Bundles `priv/protocol/schemas/*.json` (vendored from the TS repo's
  `protocol/schemas` at f5b4fe0, now owned and edited here), drops what spec §4.2 does not port (`codegen/drop.exs`) and writes:

    * `priv/protocol/bundle.json`             the bundled schema the validator loads
    * `lib/polianka/protocol/generated.ex`    catalog, op metadata, proto version, hash

  `mix polianka.gen --check` regenerates in memory and fails on drift.
  Source dir: `POLIANKA_SCHEMAS` or `priv/protocol/schemas`.
  """
  use Mix.Task

  @impl true
  def run(args) do
    check = "--check" in args
    src = System.get_env("POLIANKA_SCHEMAS") || Path.expand("priv/protocol/schemas", File.cwd!())
    {drop, _} = Code.eval_file("codegen/drop.exs")
    {bundle, generated} = build(src, drop)
    outs = [{"priv/protocol/bundle.json", bundle}, {"lib/polianka/protocol/generated.ex", generated}]

    if check do
      bad = for {p, c} <- outs, File.read(p) != {:ok, c}, do: p
      if bad != [], do: Mix.raise("protocol codegen drift: #{Enum.join(bad, ", ")} (run mix polianka.gen)")
      Mix.shell().info("protocol codegen up to date")
    else
      for {p, c} <- outs do
        File.mkdir_p!(Path.dirname(p))
        File.write!(p, c)
        Mix.shell().info("wrote #{p}")
      end
    end
  end

  @doc false
  def build(src, drop) do
    {defs, catalog, op_meta, proto} = load_sources(src)
    catalog = Map.reject(catalog, fn {t, _} -> t in drop.events end)
    op_meta = Map.reject(op_meta, fn {o, _} -> o in drop.ops end)

    for {t, m} <- catalog,
        not Map.has_key?(defs, m["payload"]),
        do: Mix.raise("catalog #{t}: unknown payload #{m["payload"]}")

    defs = prune_definitions(defs, catalog, src, drop)

    for {name, d} <- defs,
        ref <- refs(d),
        not Map.has_key?(defs, ref),
        do: Mix.raise("#{name} references dropped or unknown definition #{ref}")

    bundle = %{"definitions" => defs, "x-event-catalog" => catalog, "x-op-meta" => op_meta, "x-proto" => proto}
    bundle_json = pretty(bundle) <> "\n"
    hash = :crypto.hash(:sha256, bundle_json) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    {bundle_json, generated(catalog, op_meta, proto, Map.keys(defs), hash, drop)}
  end

  defp load_sources(src) do
    files = src |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".json")) |> Enum.sort()

    Enum.reduce(files, {%{}, %{}, %{}, 2}, fn f, {d, c, o, p} ->
      s = src |> Path.join(f) |> File.read!() |> JSON.decode!()

      d =
        Enum.reduce(Map.get(s, "definitions", %{}), d, fn {k, v}, acc ->
          if Map.has_key?(acc, k), do: Mix.raise("duplicate definition #{k} in #{f}")
          Map.put(acc, k, rewrite(v))
        end)

      {d, Map.get(s, "x-event-catalog", c), Map.get(s, "x-op-meta", o), Map.get(s, "x-proto", p)}
    end)
  end

  # Payload definitions only reachable from dropped events go too.
  defp prune_definitions(defs, catalog, src, drop) do
    kept_payloads = catalog |> Map.values() |> Enum.map(& &1["payload"]) |> MapSet.new()

    dropped_payloads =
      for(t <- drop.events, m = all_catalog(src)[t], m != nil, do: m["payload"])
      |> Enum.reject(&(MapSet.member?(kept_payloads, &1) or referenced?(&1, Map.drop(defs, [&1]))))

    Map.drop(defs, dropped_payloads ++ Map.get(drop, :definitions, []))
  end

  defp all_catalog(src) do
    src |> Path.join("events.json") |> File.read!() |> JSON.decode!() |> Map.get("x-event-catalog", %{})
  end

  defp rewrite(%{"$ref" => r} = m) when is_binary(r),
    do:
      Map.new(m, fn
        {"$ref", r} -> {"$ref", r |> String.split("#/definitions/") |> List.last()}
        {k, v} -> {k, rewrite(v)}
      end)

  defp rewrite(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, rewrite(v)} end)
  defp rewrite(l) when is_list(l), do: Enum.map(l, &rewrite/1)
  defp rewrite(x), do: x

  defp refs(%{"$ref" => r} = m), do: [r | Enum.flat_map(Map.delete(m, "$ref"), fn {_, v} -> refs(v) end)]
  defp refs(m) when is_map(m), do: Enum.flat_map(m, fn {_, v} -> refs(v) end)
  defp refs(l) when is_list(l), do: Enum.flat_map(l, &refs/1)
  defp refs(_), do: []

  defp referenced?(name, defs), do: Enum.any?(defs, fn {_, d} -> name in refs(d) end)

  # Deterministic JSON: sorted keys, two-space indent.
  defp pretty(t, ind \\ "")

  defp pretty(m, ind) when is_map(m) and map_size(m) == 0,
    do:
      (
        _ = ind
        "{}"
      )

  defp pretty(m, ind) when is_map(m) do
    i2 = ind <> "  "
    body = m |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(fn {k, v} -> i2 <> JSON.encode!(k) <> ": " <> pretty(v, i2) end)
    "{\n" <> Enum.join(body, ",\n") <> "\n" <> ind <> "}"
  end

  defp pretty([], _), do: "[]"

  defp pretty(l, ind) when is_list(l) do
    if Enum.all?(l, &(not is_map(&1) and not is_list(&1))) do
      JSON.encode!(l)
    else
      i2 = ind <> "  "
      "[\n" <> Enum.map_join(l, ",\n", &(i2 <> pretty(&1, i2))) <> "\n" <> ind <> "]"
    end
  end

  defp pretty(x, _), do: JSON.encode!(x)

  defp generated(catalog, op_meta, proto, def_names, hash, drop) do
    cat = catalog_rows(catalog)
    ops = op_rows(op_meta)

    """
    # GENERATED by `mix polianka.gen` from priv/protocol/schemas minus spec §4.2. Do not edit.
    defmodule Polianka.Protocol.Generated do
      @moduledoc false
      def proto_version, do: #{proto}
      def schema_hash, do: #{inspect(hash)}

      def events do
        %{
    #{cat}
        }
      end

      def ops do
        %{
    #{ops}
        }
      end

      def definitions, do: #{inspect(Enum.sort(def_names), limit: :infinity)}
      def dropped_events, do: #{inspect(Enum.sort(drop.events), limit: :infinity)}
      def dropped_ops, do: #{inspect(Enum.sort(drop.ops), limit: :infinity)}
    end
    """
    |> Code.format_string!()
    |> IO.iodata_to_binary()
    |> Kernel.<>("\n")
  end

  defp catalog_rows(catalog) do
    catalog
    |> Enum.sort()
    |> Enum.map_join(",\n", fn {t, m} ->
      "      #{inspect(t)} => %{class: #{inspect(m["class"])}, payload: #{inspect(m["payload"])}, takeaway_required: #{inspect(m["takeaway_required"] == true)}}"
    end)
  end

  defp op_rows(op_meta) do
    op_meta
    |> Enum.sort()
    |> Enum.map_join(",\n", fn {o, m} ->
      "      #{inspect(o)} => %{q: #{inspect(m["q"] == true)}, d: #{inspect(m["d"] == true)}, h: #{inspect(m["h"] == true)}}"
    end)
  end
end
