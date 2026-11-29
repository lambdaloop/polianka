defmodule PoliankaWeb.Ptable do
  @moduledoc """
  Native tables, one look for every table on the hub (port of the TS hub's `web/tables.py` + `_table.html`):
  inline post/result tables (`hub_post`/`hub_result` `tables`, attachment `meta.table`), CSV/TSV attachments
  (`/table/:sha`, `/api/table/:sha`) and markdown tables (`SessionLive.Md` emits the same shell).

  `view/2` builds the view model (number formats are the d3-style subset shared with the TS hub: `,.2f`, `.1%`,
  `.3e`, `d`, `.4g`), `ptable/1` renders it: sticky header, units and better-arrows in the header, right-aligned
  tabular numerals for numeric columns, the best value per `better` column starred, zebra rows, horizontal scroll
  on narrow screens, a "+N more rows" collapse (CSS only, no JS needed) and the note as a footnote.
  """
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]

  @format ~r/^(,?)(?:\.(\d{1,2}))?([fe%dg])$/
  @num ~r/^\s*[-+]?(\d[\d,]*\.?\d*|\.\d+)(e[-+]?\d+)?\s*(%|[a-zµ]{1,3})?\s*$/iu
  @pm ~r/^\s*[-+]?\d[\d,.]*\s*(±|\+\/-)\s*\d/u
  @lead ~r/^\s*([-+]?(?:\d[\d,]*\.?\d*|\.\d+)(?:e[-+]?\d+)?)/i
  @local_max 200

  # ------------------------------------------------------------------ numbers

  @doc "Format a number like the TS hub (`tables.fmt_number`): default ints as is, floats to 4 significant digits."
  def fmt_number(v, fmt \\ nil)
  def fmt_number(true, _), do: "true"
  def fmt_number(false, _), do: "false"

  def fmt_number(v, fmt) when is_number(v) do
    case Regex.run(@format, fmt || "") do
      # Float.round accepts 0..15 only
      [_, comma, p, t] -> formatted(v * 1.0, comma, if(p == "", do: nil, else: min(String.to_integer(p), 15)), t)
      _ -> plain_number(v)
    end
  end

  def fmt_number(v, _), do: to_string(v)

  defp formatted(fv, _comma, prec, "%"), do: fixed(fv * 100, prec || 0) <> "%"
  defp formatted(fv, _comma, prec, "e"), do: expo(fv, prec || 6)

  defp formatted(fv, comma, prec, t) do
    s =
      case t do
        "f" -> fixed(fv, prec || 6)
        "d" -> Integer.to_string(round(fv))
        "g" -> sig(fv, prec || 6)
      end

    if comma == ",", do: group(s), else: s
  end

  defp plain_number(v) when is_integer(v), do: Integer.to_string(v)
  defp plain_number(v) when v == trunc(v) and abs(v) < 1.0e15, do: Integer.to_string(trunc(v))
  defp plain_number(v), do: sig(v, 4)

  defp fixed(v, p), do: :erlang.float_to_binary(v * 1.0, decimals: p) |> neg_zero()
  defp neg_zero("-" <> r = s), do: if(String.trim(r, "0") in ["", "."], do: r, else: s)
  defp neg_zero(s), do: s

  defp expo(v, p) do
    if v == 0 do
      fixed(0.0, p) <> "e+0"
    else
      e = floor(:math.log10(abs(v)))
      m = v / :math.pow(10, e)
      {m, e} = if abs(Float.round(m, p)) >= 10, do: {m / 10, e + 1}, else: {m, e}
      fixed(m, p) <> "e" <> if(e < 0, do: "-", else: "+") <> Integer.to_string(abs(e))
    end
  end

  # significant digits like JS Number(v.toPrecision(p)) / Python %g, trailing zeros dropped
  defp sig(v, _p) when v == 0, do: "0"

  defp sig(v, p) do
    e = floor(:math.log10(abs(v)))
    r = Float.round(v / :math.pow(10, e), p - 1)
    {r, e} = if abs(r) >= 10, do: {r / 10, e + 1}, else: {r, e}

    if e < -4 or e >= p do
      strip(fixed(r, p - 1)) <> "e" <> if(e < 0, do: "-", else: "+") <> Integer.to_string(abs(e))
    else
      strip(fixed(v, max(p - 1 - e, 0)))
    end
  end

  defp strip(s),
    do: if(String.contains?(s, "."), do: s |> String.trim_trailing("0") |> String.trim_trailing("."), else: s)

  defp group(s) do
    {sign, s} = if String.starts_with?(s, "-"), do: {"-", String.slice(s, 1..-1//1)}, else: {"", s}
    [i | f] = String.split(s, ".", parts: 2)

    i =
      i
      |> String.reverse()
      |> String.graphemes()
      |> Enum.chunk_every(3)
      |> Enum.map_join(",", &Enum.join/1)
      |> String.reverse()

    sign <> i <> Enum.map_join(f, &("." <> &1))
  end

  @doc "Sort/compare value of a cell: numbers as is, strings by their leading number ('0.91 ± 0.02', '12 s', '3,400')."
  def num_value(v) when is_boolean(v) or is_nil(v), do: nil
  def num_value(v) when is_number(v), do: v * 1.0

  def num_value(v) do
    case Regex.run(@lead, to_string(v)) do
      [_, n] ->
        case Float.parse(n |> String.replace(",", "") |> String.replace_prefix("+", "") |> dot0()) do
          {f, _} -> f
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp dot0("." <> _ = s), do: "0" <> s
  defp dot0("-." <> r), do: "-0." <> r
  defp dot0(s), do: if(String.ends_with?(s, "."), do: s <> "0", else: s)

  def numeric_cell?(v) when is_boolean(v), do: false
  def numeric_cell?(v) when is_number(v), do: true
  def numeric_cell?(nil), do: false
  def numeric_cell?(v), do: (s = to_string(v)) && (Regex.match?(@num, s) or Regex.match?(@pm, s))

  # ------------------------------------------------------------------ view model

  defp norm_columns(cols) when is_list(cols) do
    for c <- cols, c = norm_col(c), c != nil, do: c
  end

  defp norm_columns(_), do: []

  defp norm_col(c) when is_binary(c) or is_number(c), do: %{"name" => to_string(c)}

  defp norm_col(%{} = c) do
    c = Map.new(c, fn {k, v} -> {to_string(k), v} end)
    if c["name"] != nil, do: Map.take(c, ~w(name unit format better align type)) |> Map.update!("name", &to_string/1)
  end

  defp norm_col(_), do: nil

  @num_types ~w(TINYINT SMALLINT INTEGER BIGINT HUGEINT UTINYINT USMALLINT UINTEGER UBIGINT FLOAT REAL DOUBLE DECIMAL INT)

  @doc """
  View model for `ptable/1`. spec = `%{title?, columns, rows?, total_rows?, note?, highlight?}`; columns are names or
  `%{name, unit?, format?, better? (higher|lower), align?}`; rows are lists or maps keyed by column name.
  opts: `sha:`, `name:`, `caption:`.
  """
  def view(spec, opts \\ []) do
    spec = if is_map(spec), do: spec, else: %{}
    rows0 = g(spec, :rows)
    rows0 = if is_list(rows0), do: rows0, else: nil
    columns = columns_of(norm_columns(g(spec, :columns)), rows0)
    n = length(columns)
    local = rows0 != nil and length(rows0) <= @local_max
    rows = if local, do: Enum.map(rows0, fn r -> as_list(r, columns) |> pad(n) end), else: []
    num = num_flags(columns, rows, n)
    highlight = g(spec, :highlight) != false
    best = if highlight, do: best_rows(columns, rows), else: List.duplicate(-1, n)

    %{
      title: str(g(spec, :title)),
      note: str(g(spec, :note)),
      columns: head_cols(columns, num),
      rows: body_rows(rows, columns, best, n),
      total: int(g(spec, :total_rows)) || if(rows0, do: length(rows0), else: 0),
      local: local,
      sha: opts[:sha],
      name: opts[:name],
      caption: opts[:caption],
      highlight: highlight
    }
  end

  defp columns_of([], [%{} | _] = rows0), do: rows0 |> hd() |> Map.keys() |> Enum.map(&%{"name" => to_string(&1)})
  defp columns_of(columns, _), do: columns

  defp num_flags(columns, rows, n) do
    if rows != [],
      do: for(j <- 0..(n - 1)//1, do: numeric_col?(rows, j)),
      else:
        for(
          c <- columns,
          do:
            String.upcase(to_string(c["type"] || ""))
            |> then(fn t -> Enum.any?(@num_types, &String.starts_with?(t, &1)) end)
        )
  end

  defp head_cols(columns, num) do
    for {c, j} <- Enum.with_index(columns) do
      align = c["align"] || if(Enum.at(num, j), do: "right", else: "left")

      Map.merge(c, %{
        "num" => Enum.at(num, j),
        "align" => align,
        "label" => c["name"],
        "arrow" => %{"higher" => "↑", "lower" => "↓"}[c["better"]]
      })
    end
  end

  defp body_rows(rows, columns, best, n) do
    for {r, i} <- Enum.with_index(rows) do
      for {v, j} <- r |> Enum.take(n) |> Enum.with_index() do
        nv = num_value(v)

        %{
          text: fmt_cell(v, Enum.at(columns, j)),
          raw: if(v == nil, do: "", else: raw(v)),
          sort: if(nv == nil, do: "", else: to_string(nv)),
          best: Enum.at(best, j) == i and v != nil
        }
      end
    end
  end

  defp str(nil), do: nil
  defp str(""), do: nil
  defp str(s), do: to_string(s)
  defp int(n) when is_integer(n), do: n
  defp int(_), do: nil
  defp raw(v) when is_binary(v), do: v
  defp raw(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp raw(v), do: JSON.encode!(v)

  defp as_list(r, _cols) when is_list(r), do: r
  defp as_list(%{} = r, cols), do: Enum.map(cols, &(Map.get(r, &1["name"]) || Map.get(r, safe_atom(&1["name"]))))
  defp as_list(r, _), do: [r]

  defp safe_atom(s) do
    String.to_existing_atom(s)
  rescue
    _ -> nil
  end

  defp pad(r, n) when length(r) >= n, do: r
  defp pad(r, n), do: r ++ List.duplicate(nil, n - length(r))

  defp numeric_col?(rows, j) do
    vals = rows |> Enum.map(&Enum.at(&1, j)) |> Enum.reject(&(&1 in [nil, ""]))
    vals != [] and Enum.all?(vals, &numeric_cell?/1)
  end

  @doc "Row index of the best value per column (`better` higher|lower), -1 when none or fewer than two values."
  def best_rows(columns, rows) do
    for {c, j} <- Enum.with_index(columns) do
      better = c["better"]

      if better in ["higher", "lower"] do
        vals = for {r, i} <- Enum.with_index(rows), v = num_value(Enum.at(r, j)), v != nil, do: {v, i}

        case vals do
          [_, _ | _] ->
            pick = if better == "higher", do: &Enum.max_by/2, else: &Enum.min_by/2
            # first one wins ties, like the TS hub (strict comparison)
            {_, i} = pick.(vals, &elem(&1, 0))
            i

          _ ->
            -1
        end
      else
        -1
      end
    end
  end

  def fmt_cell(nil, _), do: ""
  def fmt_cell(true, _), do: "true"
  def fmt_cell(false, _), do: "false"
  def fmt_cell(v, col) when is_number(v), do: fmt_number(v, col && col["format"])
  def fmt_cell(v, _) when is_binary(v), do: v
  def fmt_cell(v, _), do: raw(v)

  @tabular ~w(csv tsv json jsonl ndjson parquet)

  @doc "Is this attachment a table (kind table, or a CSV/TSV/JSON/parquet file)?"
  def tabular?(%{} = a) do
    a = Map.new(a, fn {k, v} -> {to_string(k), v} end)
    meta = if is_map(a["meta"]), do: a["meta"], else: %{}

    cond do
      a["kind"] == "table" ->
        true

      a["kind"] not in ["file", nil] ->
        false

      true ->
        name = a["name"] || meta["name"] || a["local_path"] || ""
        ext = name |> Path.extname() |> String.trim_leading(".") |> String.downcase()
        ext in @tabular or (a["mime"] || "") in ~w(text/csv text/tab-separated-values application/vnd.apache.parquet)
    end
  end

  def tabular?(_), do: false

  @doc "Table view of an attachment (inline `meta.table` rows, else a server-paged view of its blob), or nil."
  def attachment_view(%{} = a) do
    a = Map.new(a, fn {k, v} -> {to_string(k), v} end)

    if tabular?(a) do
      sha =
        case a["blob"] do
          b when is_binary(b) -> b |> String.replace_prefix("sha256:", "") |> str()
          _ -> nil
        end

      meta = if is_map(a["meta"]), do: a["meta"], else: %{}
      t = meta["table"]
      name = a["name"] || meta["name"]

      cond do
        is_map(t) and (t["columns"] || []) != [] ->
          v = view(t, sha: sha, name: name, caption: a["caption"])
          if v.local or sha, do: v

        sha ->
          %{
            title: nil,
            note: nil,
            columns: [],
            rows: [],
            total: nil,
            local: false,
            sha: sha,
            name: name,
            caption: a["caption"],
            highlight: true
          }

        true ->
          nil
      end
    end
  end

  def attachment_view(_), do: nil

  # ------------------------------------------------------------------ components

  @doc """
  The table card. `t` is a `view/2` (or `attachment_view/1`) map; `limit` rows show before a "+N more rows" toggle
  (0: all). A remote (server-paged) table without rows links to its full-screen page.
  """
  attr :t, :map, required: true
  attr :id, :string, default: nil
  attr :limit, :integer, default: 12
  attr :class, :any, default: nil

  def ptable(assigns) do
    t = assigns.t
    n = length(t.rows)
    limit = if assigns.limit > 0 and n > assigns.limit + 2, do: assigns.limit, else: 0
    id = assigns.id || "pt-" <> Integer.to_string(:erlang.phash2({t.title, t.columns, t.rows, t.sha}), 36)

    assigns =
      assign(assigns,
        n: n,
        lim: limit,
        cid: id <> "-more",
        title: t.title || t[:caption] || (!t.local && t.name) || nil,
        has_best: t.highlight and Enum.any?(t.rows, fn r -> Enum.any?(r, & &1.best) end)
      )

    ~H"""
    <div class={["ptable", !@t.local && "remote", @class]} id={@id} data-ptable={if @t.local, do: "local", else: "remote"} data-sha={@t.sha}>
      <input :if={@lim > 0} type="checkbox" class="tmore-cb" id={@cid} hidden />
      <div :if={@title} class="tbar"><span class="ttl">{@title}</span><span class="grow"></span></div>
      <div :if={@t.local} class="tscroll"><table class="data"><thead><tr><th :for={c <- @t.columns} class={acls(c["align"])} data-c={c["name"]} data-better={c["better"]}>{c["label"]}<span :if={c["unit"]} class="unit">{c["unit"]}</span><span :if={c["arrow"]} class="arr">{c["arrow"]}</span></th></tr></thead><tbody><tr :for={{r, i} <- Enum.with_index(@t.rows)} class={@lim > 0 and i >= @lim && "xrow"}><td :for={{x, j} <- Enum.with_index(r)} class={[acls(Enum.at(@t.columns, j)["align"]), x.best && "best", String.length(x.text) > 60 && "wrap"]} data-sort={if x.sort != "", do: x.sort} title={cond do x.raw != x.text -> x.raw; String.length(x.text) > 24 -> x.text; true -> nil end}>{x.text}</td></tr><tr :if={@t.rows == []} class="empty-row"><td colspan={max(length(@t.columns), 1)}>no rows</td></tr></tbody></table></div>
      <div :if={!@t.local} class="tscroll"><div class="tremote">{if @t.total, do: "#{@t.total} rows", else: "table"} · <a href={"/table/#{@t.sha}"}>open table</a></div></div>
      <label :if={@lim > 0} for={@cid} class="tmore"><span class="m">+{@n - @lim} more rows</span><span class="l">fewer rows</span></label>
      <div :if={@t.note} class="tnote">{@t.note}</div>
      <div class="tfoot"><span class="tinfo">{if @t.local, do: "#{@n} row#{if @n != 1, do: "s"}", else: ""}</span><span :if={@has_best} class="tbest">★ best</span><span class="grow"></span><a :if={@t.sha} class="tbtn" href={"/blob/#{@t.sha}"} download={@t.name || "table.csv"} title="download">↓ CSV</a><a :if={@t.sha} class="tbtn" href={"/table/#{@t.sha}"} title="full screen">⤢</a></div>
    </div>
    """
  end

  @doc "A `tables` list from hub_post/hub_result args (chat tool cards, report cards): one ptable each."
  attr :tables, :list, required: true
  attr :limit, :integer, default: 8

  def tables(assigns) do
    assigns = assign(assigns, :views, for(t <- List.wrap(assigns.tables), is_map(t), do: view(t)))

    ~H"""
    <div :for={t <- @views} class="ptables"><.ptable t={t} limit={@limit} /></div>
    """
  end

  defp acls("right"), do: "num"
  defp acls("center"), do: "ctr"
  defp acls(_), do: nil
end
