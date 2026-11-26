defmodule PoliankaWeb.ReportCard do
  @moduledoc """
  A session's turn report (the `session.reported` payload, or one item of a manager chat
  `polianka.report` entry) as a readable card: the takeaway's first sentence as the title, the rest
  as markdown (bullets, tables, links, images), duration and cost chips, the structured report's
  commits / not done / next lists when present, and the result ids it already posted as links.
  Rendered through the shared feed card (`item/1`): a quiet one-line row that opens the popup.
  """
  use Phoenix.Component
  alias PoliankaWeb.SessionLive.Md

  @long 180
  @rlabel %{
    "done" => "done",
    "blocked" => "blocked · needs you",
    "errored" => "errored",
    "aborted" => "stopped",
    "killed" => "killed",
    "fyi" => "fyi",
    "waiting" => "waiting"
  }

  @doc "Report item → view map (pure)."
  def view(r) when is_map(r) do
    rep = map(get(r, "report"))
    tk = String.trim(to_string(get(r, "takeaway") || get(rep, "takeaway") || ""))
    {title, rest} = split(tk)
    reason = to_string(get(r, "reason") || "report")
    d = get(r, "duration_s")
    c = get(r, "cost_usd")

    %{
      name: get(r, "name"),
      session: get(r, "session"),
      reason: reason,
      label: @rlabel[reason] || String.replace(reason, "_", " "),
      at: get(r, "at"),
      title: title,
      rest: rest,
      dur: if(is_number(d), do: dur(d)),
      cost: if(is_number(c), do: "$" <> :erlang.float_to_binary(c / 1, decimals: 2)),
      waiting: get(r, "waiting_for"),
      commits: for(x <- List.wrap(get(rep, "commits")), s = commit(x), do: s),
      not_done: texts(get(rep, "not_done")),
      next: texts(get(rep, "next")),
      results: Enum.filter(List.wrap(get(r, "result_ids")), &is_binary/1),
      # alert-tier chat card (ReportLive.Components.repalert): first image figure as thumbnail, session status
      thumb: Enum.find(List.wrap(get(r, "media")), &(is_map(&1) and (&1["fig"] == "image" or &1["kind"] == "image"))),
      status: get(r, "status"),
      long: false
    }
    |> then(&Map.put(&1, :long, long?(&1)))
  end

  def view(_), do: view(%{})

  defp long?(v) do
    lists = length(v.commits) + length(v.not_done) + length(v.next)
    String.length(v.rest) > @long or length(String.split(v.rest, "\n")) > 3 or lists > 2 or (lists > 0 and v.rest != "")
  end

  @doc "Normalised title, for matching a report against the session's own posts."
  def key(text),
    do:
      text
      |> to_string()
      |> split()
      |> elem(0)
      |> plain()
      |> String.downcase()
      |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
      |> String.trim()

  @doc "Takeaway → {title, rest}: the first line, or its first sentence when the line is long."
  def split(tk) do
    [first | more] = String.split(tk, "\n", parts: 2) ++ [""]
    more = more |> List.first() |> to_string()
    first = String.trim(first)

    {t, r} =
      case Regex.run(~r/^(.{20,200}?[.!?:])\s+(.+)$/su, first) do
        [_, a, b] when byte_size(first) > 160 -> {a, b}
        _ -> {first, ""}
      end

    rest = [r, String.trim(more)] |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n")
    {plain(t) |> String.replace(~r/:$/, ""), rest}
  end

  defp plain(s),
    do:
      s
      |> to_string()
      |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/, "\\1")
      |> String.replace(~r/(\*\*|`|~~|^#+\s*|^[-*]\s+)/, "")
      |> String.trim()

  defp dur(s) when s < 60, do: "#{round(s)}s"
  defp dur(s) when s < 3600, do: "#{round(s / 60)}m"
  defp dur(s), do: "#{div(round(s), 3600)}h #{String.pad_leading("#{div(rem(round(s), 3600), 60)}", 2, "0")}m"

  defp commit(x) when is_binary(x), do: x

  defp commit(x) when is_map(x),
    do:
      [String.slice(to_string(get(x, "sha") || ""), 0, 7), get(x, "msg") || get(x, "message")]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" ")

  defp commit(_), do: nil

  defp texts(l),
    do:
      for(
        x <- List.wrap(l),
        t = if(is_map(x), do: get(x, "text") || get(x, "title"), else: x),
        is_binary(t),
        String.trim(t) != "",
        do: t
      )

  defp map(m) when is_map(m), do: m
  defp map(_), do: %{}

  defp get(m, k), do: Map.get(m, k) || Map.get(m, String.to_atom(k))

  @doc """
  Report → feed item (the same map shape as `ReportLive.Model` feed items, kind "report"), so turn
  reports share the report page's card, its quiet one-line form and the popup viewer. The id is
  stable for the same report (session + time), so a click can find it again.
  """
  def item(r) when is_map(r) do
    v = view(r)
    at = to_string(v.at || "")

    id =
      "rep-" <>
        (:crypto.hash(:sha256, "#{v.session}|#{at}|#{v.title}") |> Base.encode16(case: :lower) |> binary_part(0, 12))

    %{
      id: id,
      kind: "report",
      level: "report",
      key: false,
      at: at,
      takeaway: if(v.title == "", do: "report", else: v.title),
      text: v.rest,
      figures: [],
      tables: [],
      files: [],
      docs: [],
      status: v.label,
      older_items: [],
      supersedes: 0,
      metrics: [],
      confidence: nil,
      vids: [],
      imgs: [],
      thumb: nil,
      new: false,
      deployed: nil,
      node: v.session,
      rep: v
    }
  end

  attr :v, :map, required: true

  @doc "The report body for the popup: markdown rest, waiting, commits / not done / next."
  def body(assigns) do
    ~H"""
    <div :if={@v.rest != ""} class="md rc-b">{Md.html(@v.rest)}</div>
    <p :if={@v.waiting} class="rc-wait small muted">waiting for {@v.waiting}</p>
    <div :if={@v.commits != []} class="rc-l"><span class="rc-lk">commits</span><ul><li :for={c <- @v.commits}><code>{c}</code></li></ul></div>
    <div :if={@v.not_done != []} class="rc-l"><span class="rc-lk">not done</span><ul><li :for={t <- @v.not_done}>{t}</li></ul></div>
    <div :if={@v.next != []} class="rc-l"><span class="rc-lk">next</span><ul><li :for={t <- @v.next}>{t}</li></ul></div>
    """
  end
end
