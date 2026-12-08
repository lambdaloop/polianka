defmodule PoliankaWeb.Read.PagesB do
  @moduledoc """
  Read side of the metrics page (parity row 22).

  Data comes from `src/0` (app env `:test_pagesb_src`, default `PoliankaWeb.Read`): `table/3` and `topics/1`.
  `series/3` is pure.

  Metrics: the TS hub rolls `metrics_daily` up from SQL over events/commands. The Elixir store has no
  such table, so the view derives daily counts from the projection rows' timestamps (sessions,
  results, asks, ledger entries) plus a current snapshot (open asks, missing model, key result reject
  share, cost). Event-level measures (ingest lag, command latency) are on /dashboard instead.
  """

  @t 2_000

  def src, do: Polianka.Config.get(:test_pagesb_src)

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
end
