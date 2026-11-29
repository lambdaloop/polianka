defmodule PoliankaWeb.TableController do
  @moduledoc """
  Tabular attachments (CSV/TSV/JSON/JSONL), like the TS hub's `/table/{sha}` (full-screen table page) and
  `/api/table/{sha}` (one server-paged, sorted, filtered page as JSON). The TS hub converts to parquet with
  duckdb; here the blob is parsed in memory per request (capped at 32 MB; blobs are immutable).
  Parquet blobs cannot be read here: there is no pure-Elixir/Erlang parquet reader (Explorer and duckdb are
  native NIF/ports this release does not ship), so they answer 415 with a page that says so and links the
  download, instead of a bare 404.
  """
  use Phoenix.Controller, formats: [:html, :json]
  alias Polianka.{Blobs, EventStore}
  alias PoliankaWeb.Ptable

  @hex ~r/\A[0-9a-f]{64}\z/
  @max_bytes 32_000_000
  @page 100
  @parquet_msg "Parquet tables cannot be shown on this hub (no parquet reader is available); download the file to open it locally."

  # ---------------------------------------------------------------- JSON page
  def api(conn, %{"sha" => sha} = p) do
    with true <- Regex.match?(@hex, sha) || :nf,
         {:ok, offset} <- nonneg(p["offset"], 0),
         {:ok, limit} <- nonneg(p["limit"], 50),
         true <- (limit >= 1 and limit <= 500) || :bad,
         {:ok, t} <- load(sha) do
      sort = p["sort"]

      if sort != nil and sort not in Enum.map(t.columns, & &1["name"]) do
        conn |> put_status(400) |> json(%{error: "invalid sort column"})
      else
        json(conn, page(t, offset, limit, sort, p["dir"] == "desc", p["q"]))
      end
    else
      :bad ->
        conn |> put_status(400) |> json(%{error: "invalid_args"})

      :parquet ->
        conn
        |> put_status(415)
        |> json(%{error: "parquet_unsupported", message: @parquet_msg, download: "/blob/" <> sha})

      _ ->
        conn |> put_status(404) |> json(%{error: "table unavailable"})
    end
  end

  defp show_assigns(t, sha, p) do
    offset = offset_param(p["offset"])
    sort = if p["sort"] in Enum.map(t.columns, & &1["name"]), do: p["sort"]
    pg = page(t, offset, @page, sort, p["dir"] == "desc", p["q"])
    spec = %{"columns" => Enum.map(t.columns, &Map.take(&1, ["name"])), "rows" => pg.rows}
    v = Ptable.view(spec, sha: sha, name: t.name) |> Map.put(:title, title(t.name, sha))

    [page_title: v.title, t: v, sha: sha, pg: pg, offset: offset, sort: sort, desc: p["dir"] == "desc", q: p["q"]]
  end

  # ---------------------------------------------------------------- full-screen page
  def show(conn, %{"sha" => sha} = p) do
    with true <- Regex.match?(@hex, sha), {:ok, t} <- load(sha) do
      conn |> put_view(html: __MODULE__.HTML) |> render(:show, show_assigns(t, sha, p))
    else
      :parquet ->
        conn
        |> put_resp_content_type("text/html")
        |> send_resp(
          415,
          ~s(<!doctype html><meta charset="utf-8"><title>Parquet table</title><body style="font:15px system-ui;margin:2rem"><p>#{@parquet_msg}</p><p><a href="/blob/#{sha}" download>Download the parquet file</a></p></body>)
        )

      _ ->
        send_resp(conn, 404, "table unavailable")
    end
  end

  # a bad ?offset= (negative, not a number) means the first page, never a 500
  @doc false
  def offset_param(v) do
    case nonneg(v, 0) do
      {:ok, o} -> o
      :bad -> 0
    end
  end

  defp nonneg(nil, d), do: {:ok, d}

  defp nonneg(s, _) do
    case Integer.parse(to_string(s)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :bad
    end
  end

  @doc false
  def page(t, offset, limit, sort, desc, q) do
    rows =
      case q do
        q when is_binary(q) and q != "" ->
          ql = String.downcase(q)

          Enum.filter(t.rows, fn r ->
            Enum.any?(r, &(&1 != nil and String.contains?(String.downcase(to_string(&1)), ql)))
          end)

        _ ->
          t.rows
      end

    rows =
      if sort do
        j = Enum.find_index(t.columns, &(&1["name"] == sort))
        {nils, vals} = Enum.split_with(rows, &(Enum.at(&1, j) in [nil, ""]))
        sorted = Enum.sort_by(vals, &sort_key(Enum.at(&1, j)), if(desc, do: :desc, else: :asc))
        sorted ++ nils
      else
        rows
      end

    %{columns: t.columns, total: length(rows), rows: rows |> Enum.drop(offset) |> Enum.take(limit)}
  end

  defp sort_key(v) when is_number(v), do: {0, v, ""}
  defp sort_key(v), do: {1, 0, to_string(v)}

  defp title(n, sha), do: if(is_binary(n) and n != "", do: n, else: String.slice(sha, 0, 12))

  # ---------------------------------------------------------------- parse
  @doc false
  def load(sha) do
    store = Polianka.Config.get(:test_blob_store)
    {mime, name, size} = meta(store, sha)

    with true <- not parquet?(mime, name) || :parquet,
         kind when kind != nil <- kind(mime, name),
         true <- size == nil or size <= @max_bytes,
         {:ok, bytes} when byte_size(bytes) <= @max_bytes <- Blobs.get(sha, store: store),
         {:ok, cols, rows} <- parse(kind, bytes) do
      {:ok, %{columns: cols, rows: rows, name: name}}
    else
      :parquet -> :parquet
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  defp meta(store, sha) do
    # the index row holds the original size: a blob over the cap is refused without reading it
    case EventStore.Reader.q(store, "SELECT mime, bytes FROM blobs WHERE sha256 = ?1", [sha], 5_000) do
      {:ok, [[m, n]]} -> {if(is_binary(m), do: m), PoliankaWeb.Uploads.name(sha), if(is_integer(n), do: n)}
      _ -> {nil, nil, nil}
    end
  rescue
    _ -> {nil, nil, nil}
  end

  @doc false
  def parquet?(mime, name),
    do:
      mime in ["application/vnd.apache.parquet", "application/x-parquet", "application/parquet"] or
        String.ends_with?(String.downcase(name || ""), ".parquet")

  @doc false
  def kind(mime, name) do
    n = String.downcase(name || "")

    cond do
      mime in ["text/csv", "application/csv"] -> "csv"
      mime == "text/tab-separated-values" -> "tsv"
      mime in ["application/x-ndjson", "application/jsonl"] -> "jsonl"
      String.ends_with?(n, ".csv") -> "csv"
      String.ends_with?(n, ".tsv") -> "tsv"
      String.ends_with?(n, [".jsonl", ".ndjson"]) -> "jsonl"
      String.ends_with?(n, ".json") or mime == "application/json" -> "json"
      true -> nil
    end
  end

  @doc "Parse CSV/TSV/JSON/JSONL bytes to `{:ok, columns, rows}` (columns typed BIGINT/DOUBLE/BOOLEAN/VARCHAR)."
  def parse(kind, bytes) when kind in ["csv", "tsv"] do
    sep = if kind == "tsv", do: ?\t, else: ?,

    case csv(String.trim_leading(bytes, "\uFEFF"), sep) do
      [head | rows] -> typed_table(head, rows)
      _ -> :error
    end
  end

  def parse("json", bytes) do
    case JSON.decode(bytes) do
      {:ok, l} when is_list(l) ->
        objs(l)

      {:ok, %{"columns" => c, "rows" => r}} when is_list(c) and is_list(r) ->
        {:ok, Enum.map(c, &%{"name" => to_string(if is_map(&1), do: &1["name"], else: &1)}), r}

      _ ->
        :error
    end
  end

  def parse("jsonl", bytes) do
    bytes
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode/1)
    |> Enum.flat_map(fn
      {:ok, o} -> [o]
      _ -> []
    end)
    |> objs()
  end

  # header + raw string rows -> columns typed by inference, rows cast (short rows padded, extra cells dropped)
  defp typed_table(head, rows) do
    n = length(head)

    rows =
      rows
      |> Enum.reject(&(&1 == [""]))
      |> Enum.map(&(&1 |> Enum.take(n) |> then(fn r -> r ++ List.duplicate("", n - length(r)) end)))

    types = for j <- 0..(n - 1)//1, do: infer(Enum.map(rows, &Enum.at(&1, j)))
    rows = Enum.map(rows, fn r -> r |> Enum.zip(types) |> Enum.map(fn {v, t} -> cast(v, t) end) end)
    {:ok, Enum.zip_with(head, types, &%{"name" => &1, "type" => &2}), rows}
  end

  defp objs(l) do
    l = Enum.filter(l, &is_map/1)
    names = l |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()
    rows = Enum.map(l, fn o -> Enum.map(names, &scalar(o[&1])) end)
    {:ok, Enum.map(names, &%{"name" => &1}), rows}
  end

  defp scalar(v) when is_map(v) or is_list(v), do: JSON.encode!(v)
  defp scalar(v), do: v

  defp infer(vals) do
    vals = Enum.reject(vals, &(&1 == ""))

    cond do
      vals == [] -> "VARCHAR"
      Enum.all?(vals, &Regex.match?(~r/^[-+]?\d+$/, &1)) -> "BIGINT"
      Enum.all?(vals, &match?({_, ""}, Float.parse(fixnum(&1)))) -> "DOUBLE"
      Enum.all?(vals, &(String.downcase(&1) in ["true", "false"])) -> "BOOLEAN"
      true -> "VARCHAR"
    end
  end

  defp fixnum(s),
    do:
      s
      |> String.replace_prefix("+", "")
      |> String.replace(~r/^(-?)\./, "\\g{1}0.")
      |> String.replace(~r/\.(e|$)/i, ".0\\1")

  defp cast("", _), do: nil
  defp cast(v, "BIGINT"), do: String.to_integer(String.replace_prefix(v, "+", ""))
  defp cast(v, "DOUBLE"), do: v |> fixnum() |> Float.parse() |> elem(0)
  defp cast(v, "BOOLEAN"), do: String.downcase(v) == "true"
  defp cast(v, _), do: v

  # RFC 4180: quoted fields with "" escapes and embedded separators/newlines; CRLF or LF
  @doc false
  def csv(bin, sep), do: csv(bin, sep, [], [], [], false)

  defp csv(<<>>, _s, f, r, acc, _q), do: Enum.reverse(finish(f, r, acc))
  defp csv(<<?", ?", rest::binary>>, s, f, r, acc, true), do: csv(rest, s, [?" | f], r, acc, true)
  defp csv(<<?", rest::binary>>, s, f, r, acc, true), do: csv(rest, s, f, r, acc, false)
  defp csv(<<c::utf8, rest::binary>>, s, f, r, acc, true), do: csv(rest, s, [<<c::utf8>> | f], r, acc, true)
  defp csv(<<?", rest::binary>>, s, [], r, acc, false), do: csv(rest, s, [], r, acc, true)
  defp csv(<<c, rest::binary>>, s, f, r, acc, false) when c == s, do: csv(rest, s, [], [field(f) | r], acc, false)
  defp csv(<<?\r, ?\n, rest::binary>>, s, f, r, acc, false), do: csv(rest, s, [], [], finish(f, r, acc), false)
  defp csv(<<?\n, rest::binary>>, s, f, r, acc, false), do: csv(rest, s, [], [], finish(f, r, acc), false)
  defp csv(<<c::utf8, rest::binary>>, s, f, r, acc, false), do: csv(rest, s, [<<c::utf8>> | f], r, acc, false)
  defp csv(<<c, rest::binary>>, s, f, r, acc, q), do: csv(rest, s, [<<c>> | f], r, acc, q)

  defp field(f), do: f |> Enum.reverse() |> IO.iodata_to_binary()
  defp finish(f, r, acc), do: [Enum.reverse([field(f) | r]) | acc]

  defmodule HTML do
    @moduledoc false
    use Phoenix.Component

    def show(assigns) do
      ~H"""
      <main id="main" class="main ptable-full" style="padding:12px 16px">
        <div class="small muted" style="margin-bottom:6px"><a href="javascript:history.back()">← back</a> · {@pg.total} rows · <a href={"/blob/#{@sha}"} download>↓ download</a></div>
        <form method="get" style="display:flex;gap:6px;align-items:center;margin-bottom:6px">
          <input type="search" name="q" value={@q} placeholder="Filter…" aria-label="Filter rows" style="max-width:16em" />
          <select name="sort" aria-label="sort by"><option value="">original order</option><option :for={c <- @t.columns} value={c["name"]} selected={c["name"] == @sort}>{c["name"]}</option></select>
          <select name="dir" aria-label="direction"><option value="asc">asc</option><option value="desc" selected={@desc}>desc</option></select>
          <button type="submit" class="btn small">apply</button>
        </form>
        <PoliankaWeb.Ptable.ptable t={@t} id="ptable-full" limit={0} />
        <div class="small" style="display:flex;gap:10px;margin-top:6px">
          <a :if={@offset > 0} href={nav(assigns, max(@offset - 100, 0))}>‹ previous</a>
          <span class="muted">{if @pg.total == 0, do: "no rows", else: "#{@offset + 1}–#{min(@offset + 100, @pg.total)} of #{@pg.total}"}</span>
          <a :if={@offset + 100 < @pg.total} href={nav(assigns, @offset + 100)}>next ›</a>
        </div>
      </main>
      """
    end

    defp nav(a, off) do
      q = [offset: off, q: a.q, sort: a.sort, dir: if(a.desc, do: "desc")] |> Enum.reject(&(elem(&1, 1) in [nil, ""]))
      "/table/#{a.sha}?" <> URI.encode_query(q)
    end
  end
end
