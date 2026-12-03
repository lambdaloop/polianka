defmodule PoliankaWeb.Read.PagesB do
  @moduledoc """
  Read side of hub pages B (parity rows 21 compare, 22 metrics, 24 evals, 30 diff).

  Data comes from `src/0` (app env `:test_pagesb_src`, default `PoliankaWeb.Read`): `result/2`, `table/3`,
  `topics/1` and, optionally, `blob/1` (default `Polianka.Blobs.get/2`). The shaping functions
  (`build_compare/1`, `series/3`, `diff_lines/1`, `word_diff/2`) are pure.

  Metrics: the TS hub rolls `metrics_daily` up from SQL over events/commands. The Elixir store has no
  such table, so the view derives daily counts from the projection rows' timestamps (sessions,
  results, asks, ledger entries) plus a current snapshot (open asks, missing model, key result reject
  share, cost). Event-level measures (ingest lag, command latency) are on /dashboard instead.
  """

  @t 2_000
  @prov_keys ~w(cmd cwd commit dirty dev_commit)

  def src, do: Polianka.Config.get(:test_pagesb_src)

  # ------------------------------------------------------------------ compare (row 21)

  @doc "Results `ids` (2-6) side by side, or `near` and up to 5 comparable results. `{:ok, map} | {:error, why}`."
  def compare(ids, near \\ nil) do
    ids =
      if is_binary(near) and near != "",
        do: [near | similar(near)],
        else: ids

    rs = ids |> Enum.uniq() |> Enum.take(6) |> Enum.flat_map(&one_result/1)

    cond do
      near in [nil, ""] and length(ids) < 2 -> {:error, "2–6 result ids"}
      rs == [] -> {:error, :not_found}
      true -> {:ok, build_compare(rs)}
    end
  end

  defp one_result(id) do
    case src().result(id, timeout: @t) do
      {:ok, %{} = r} -> [norm(r)]
      _ -> []
    end
  end

  @doc "Up to `n` results comparable with `rid`: same series, else same topic sharing a metric name; newest first."
  def similar(rid, n \\ 5) do
    with {:ok, me} <- src().result(rid, timeout: @t),
         me = norm(me),
         {:ok, rows} <- src().table(me["topic"], "results", timeout: @t) do
      names = MapSet.new(Map.keys(me["metrics"]))

      rows
      |> Enum.map(&norm/1)
      |> Enum.reject(&(&1["id"] == rid or &1["status"] in ["superseded", "rejected"]))
      |> Enum.filter(fn r ->
        if me["series"],
          do: r["series"] == me["series"],
          else: not MapSet.disjoint?(names, MapSet.new(Map.keys(r["metrics"])))
      end)
      |> Enum.sort_by(&(&1["created_at"] || ""), :desc)
      |> Enum.take(n)
      |> Enum.map(& &1["id"])
    else
      _ -> []
    end
  end

  defp norm(r) do
    r
    |> Map.update("metrics", %{}, &map_or(&1))
    |> Map.update("provenance", %{}, &map_or(&1))
    |> Map.put_new("metrics", %{})
    |> Map.put_new("provenance", %{})
  end

  defp map_or(m) when is_map(m), do: m

  defp map_or(s) when is_binary(s),
    do:
      (case JSON.decode(s) do
         {:ok, %{} = m} -> m
         _ -> %{}
       end)

  defp map_or(_), do: %{}

  @doc "The TS `results.compare` shape: metrics rows with best and delta-vs-first cells, provenance and params rows (`differs`)."
  def build_compare(rs) do
    names = rs |> Enum.flat_map(&Map.keys(&1["metrics"])) |> Enum.uniq()

    metrics =
      for n <- names do
        vals = Enum.map(rs, &mval(&1["metrics"][n]))
        better = Enum.find_value(rs, "higher", &(is_map(&1["metrics"][n]) && &1["metrics"][n]["better"])) || "higher"
        nums = Enum.filter(vals, &is_number/1)
        best = if nums == [], do: nil, else: if(better == "lower", do: Enum.min(nums), else: Enum.max(nums))
        first = if is_number(hd(vals)), do: hd(vals)

        %{
          name: n,
          better: better,
          cells:
            Enum.map(
              vals,
              &%{v: &1, best: &1 != nil and &1 == best, delta: if(is_number(&1) and first != nil, do: &1 - first)}
            )
        }
      end

    prov =
      Enum.map(@prov_keys, fn k -> row(k, Enum.map(rs, & &1["provenance"][k])) end) ++
        [
          row(
            "model",
            Enum.map(rs, &Enum.join(Enum.reject([&1["model"], &1["thinking"]], fn x -> x in [nil, ""] end), " · "))
          )
        ]

    pkeys = rs |> Enum.flat_map(&Map.keys(map_or(&1["provenance"]["params"]))) |> Enum.uniq()
    params = Enum.map(pkeys, fn k -> row(k, Enum.map(rs, &map_or(&1["provenance"]["params"])[k])) end)
    %{results: rs, metrics: metrics, prov: prov, params: params}
  end

  defp mval(%{"value" => v}), do: v
  defp mval(v) when is_number(v), do: v
  defp mval(_), do: nil

  defp row(k, vals), do: %{key: k, vals: vals, differs: length(Enum.uniq(vals)) > 1}

  # ------------------------------------------------------------------ metrics (row 22)

  @doc "Scopes: \"hub\" and \"topic:<tid>\" for every topic."
  def scopes do
    case src().topics(timeout: @t) do
      {:ok, ts} -> ["hub" | Enum.map(ts, &("topic:" <> to_string(PoliankaWeb.Components.Data.g(&1, :id))))]
      _ -> ["hub"]
    end
  end

  @tables [
    {"sessions", "sessions_started"},
    {"results", "results_created"},
    {"asks", "asks_opened"},
    {"ledger_entries", "ledger_entries"}
  ]

  @doc "`{:ok, %{days: [day], names: [metric], series: %{day => %{metric => n}}, snapshot: [{metric, value}]}}` for `scope`."
  def metrics(scope, days \\ 14, today \\ Date.utc_today()) do
    tids =
      case scope do
        "topic:" <> tid ->
          [tid]

        _ ->
          scopes()
          |> Enum.flat_map(fn
            "topic:" <> t -> [t]
            _ -> []
          end)
      end

    tabs =
      Map.new(@tables, fn {tab, _} ->
        {tab,
         Enum.flat_map(tids, fn tid ->
           case src().table(tid, tab, timeout: @t) do
             {:ok, l} -> l
             _ -> []
           end
         end)}
      end)

    {:ok, Map.put(series(tabs, days, today), :snapshot, snapshot(tabs))}
  end

  @doc "Daily counts by created timestamp for the last `days` days ending `today`."
  def series(tabs, days, today) do
    ds = Enum.map((days - 1)..0//-1, &Date.to_iso8601(Date.add(today, -&1)))
    keep = MapSet.new(ds)

    s =
      for {tab, name} <- @tables, r <- Map.get(tabs, tab, []), d = day(r), MapSet.member?(keep, d), reduce: %{} do
        acc -> Map.update(acc, d, %{name => 1}, &Map.update(&1, name, 1, fn n -> n + 1 end))
      end

    %{days: ds, names: Enum.map(@tables, &elem(&1, 1)), series: s}
  end

  defp day(r) do
    case r["created_at"] || r["started_at"] || r["ts"] do
      <<d::binary-size(10), _::binary>> -> d
      _ -> nil
    end
  end

  @doc "Current values (TS rollup snapshot measures that projection rows can answer)."
  def snapshot(tabs) do
    ss = Map.get(tabs, "sessions", [])
    rs = Map.get(tabs, "results", [])
    open = tabs |> Map.get("asks", []) |> Polianka.Projection.Inbox.for_lili() |> Enum.count(&(&1["status"] == "open"))
    rev = Enum.filter(rs, &(&1["key"] in [true, 1] and &1["status"] in ["accepted", "rejected"]))
    rej = if rev == [], do: nil, else: Float.round(Enum.count(rev, &(&1["status"] == "rejected")) / length(rev), 3)
    cost = ss |> Enum.map(&(&1["cost_usd"] || 0)) |> Enum.filter(&is_number/1) |> Enum.sum()

    [
      {"sessions", length(ss)},
      {"results", length(rs)},
      {"inbox_open", open},
      {"missing_model", Enum.count(ss, &(&1["model"] in [nil, ""]))},
      {"key_result_reject_share", rej},
      {"cost_usd", Float.round(cost * 1.0, 2)}
    ]
  end

  # ------------------------------------------------------------------ evals (row 24)

  @run ~r/\A[A-Za-z0-9_.-]{1,120}\z/
  @topic ~r/\A[a-z0-9-]{1,40}\z/

  defp evals_root, do: Path.join(Polianka.Config.get(:data_dir), "evals")

  @doc "Uploaded eval runs (PUT /api/evals), newest run id first per topic. `[%{topic, run_id, feature, meta, metrics}]`."
  def evals(topic \\ nil) do
    root = evals_root()

    for t <- ls(root),
        topic in [nil, t],
        File.dir?(Path.join(root, t)),
        r <- Enum.sort(ls(Path.join(root, t)), :desc),
        d = Path.join([root, t, r]),
        {:ok, meta} <- [json(Path.join(d, "meta.json"))],
        {:ok, m} <- [json(Path.join(d, "metrics.json"))] do
      %{topic: t, run_id: r, feature: meta["feature"], meta: meta, metrics: m}
    end
  end

  @doc "One eval run with its report: `{:ok, %{topic, run_id, meta, metrics, report}}` or `{:error, :not_found}`."
  def eval(topic, run) do
    d = Path.join([evals_root(), to_string(topic), to_string(run)])

    with true <- Regex.match?(@run, run) and run not in [".", ".."] and Regex.match?(@topic, topic),
         {:ok, md} <- File.read(Path.join(d, "report.md")) do
      {:ok,
       %{
         topic: topic,
         run_id: run,
         report: md,
         meta: ok_or(json(Path.join(d, "meta.json"))),
         metrics: ok_or(json(Path.join(d, "metrics.json")))
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  defp ls(d),
    do:
      (case File.ls(d) do
         {:ok, l} -> Enum.sort(l)
         _ -> []
       end)

  defp ok_or({:ok, m}), do: m
  defp ok_or(_), do: %{}

  defp json(p) do
    with {:ok, b} <- File.read(p), {:ok, %{} = m} <- JSON.decode(b), do: {:ok, m}, else: (_ -> :error)
  end

  # ------------------------------------------------------------------ diff (row 30)

  @hex ~r/\A[0-9a-f]{64}\z/
  @max_lines 5_000

  @doc "Blob text by sha (`{:ok, text}` | `{:error, :not_found}`)."
  def blob(sha) do
    m = src()

    r =
      cond do
        not (is_binary(sha) and Regex.match?(@hex, sha)) -> {:error, :not_found}
        Code.ensure_loaded?(m) and function_exported?(m, :blob, 1) -> m.blob(sha)
        true -> Polianka.Blobs.get(sha, store: Polianka.Config.get(:test_blob_store))
      end

    case r do
      {:ok, b} when is_binary(b) -> {:ok, String.replace_invalid(b)}
      _ -> {:error, :not_found}
    end
  catch
    :exit, _ -> {:error, :not_found}
  end

  @doc "Unified diff lines classed add/del/hunk/meta/ctx (TS frag_diff), capped at 5000: `{lines, total}`."
  def diff_lines(text) do
    all = String.split(text, ~r/\r?\n/)
    all = if List.last(all) == "", do: Enum.drop(all, -1), else: all
    {Enum.map(Enum.take(all, @max_lines), &{cls(&1), &1}), length(all)}
  end

  defp cls("+++" <> _), do: "meta"
  defp cls("---" <> _), do: "meta"
  defp cls("+" <> _), do: "add"
  defp cls("-" <> _), do: "del"
  defp cls("@@" <> _), do: "hunk"
  defp cls(_), do: "ctx"

  @doc "Word diff of two texts (TS mdx.word_diff): `%{ops: [{:eq | :ins | :del, text}], added, removed, same}`."
  def word_diff(old, new) do
    tok = &Regex.split(~r/(\s+)/, &1, include_captures: true, trim: true)
    ops = List.myers_difference(tok.(old), tok.(new)) |> Enum.map(fn {k, l} -> {k, Enum.join(l)} end)

    words = fn k ->
      ops |> Enum.filter(&(elem(&1, 0) == k)) |> Enum.map(&length(String.split(elem(&1, 1)))) |> Enum.sum()
    end

    a = words.(:ins)
    d = words.(:del)
    %{ops: ops, added: a, removed: d, same: a == 0 and d == 0}
  end
end
