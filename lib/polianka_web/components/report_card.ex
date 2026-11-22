defmodule PoliankaWeb.ReportCard do
  @moduledoc """
  A session's turn report (the `session.reported` payload, or one item of a manager chat
  `polianka.report` entry) as a readable card: the takeaway's first sentence as the title, the rest
  as markdown (bullets, tables, links, images), duration and cost chips, the structured report's
  commits / not done / next lists when present, and the result ids it already posted as links.
  Long bodies start collapsed. Used in the manager chat, a session's own transcript and the
  report page's dated list.
  """
  use Phoenix.Component
  alias PoliankaWeb.SessionLive.Md

  @long 480
  @rlabel %{"done" => "done", "blocked" => "blocked · needs you", "errored" => "errored", "aborted" => "stopped",
    "killed" => "killed", "fyi" => "fyi", "waiting" => "waiting"}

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
      long: String.length(rest) > @long or length(String.split(rest, "\n")) > 10
    }
  end

  def view(_), do: view(%{})

  @doc "Normalised title, for matching a report against the session's own posts."
  def key(text), do: text |> to_string() |> split() |> elem(0) |> plain() |> String.downcase() |> String.replace(~r/[^\p{L}\p{N}]+/u, " ") |> String.trim()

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

  defp plain(s), do: s |> to_string() |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/, "\\1") |> String.replace(~r/(\*\*|`|~~|^#+\s*|^[-*]\s+)/, "") |> String.trim()

  defp dur(s) when s < 60, do: "#{round(s)}s"
  defp dur(s) when s < 3600, do: "#{round(s / 60)}m"
  defp dur(s), do: "#{div(round(s), 3600)}h #{String.pad_leading("#{div(rem(round(s), 3600), 60)}", 2, "0")}m"

  defp commit(x) when is_binary(x), do: x
  defp commit(x) when is_map(x), do: [String.slice(to_string(get(x, "sha") || ""), 0, 7), get(x, "msg") || get(x, "message")] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" ")
  defp commit(_), do: nil

  defp texts(l), do: for(x <- List.wrap(l), t = (if is_map(x), do: get(x, "text") || get(x, "title"), else: x), is_binary(t), String.trim(t) != "", do: t)

  defp map(m) when is_map(m), do: m
  defp map(_), do: %{}

  defp get(m, k), do: Map.get(m, k) || Map.get(m, String.to_atom(k))

  attr :r, :map, required: true
  attr :id, :string, required: true
  attr :date, :boolean, default: false, doc: "show the date with the time (report page list)"
  attr :who, :boolean, default: true, doc: "show the session name (manager chat)"

  def rcard(assigns) do
    assigns = assign(assigns, v: view(assigns.r))

    ~H"""
    <article class={"rcard rr-#{@v.reason}"} id={@id}>
      <header class="rc-h">
        <span class="rc-k">report</span>
        <%= if @who && @v.name do %>
          <a :if={@v.session} class="rc-who" href={"/n/#{@v.session}/report"}>{@v.name}</a>
          <span :if={!@v.session} class="rc-who">{@v.name}</span>
        <% end %>
        <span class="rc-lab">{@v.label}</span>
        <span :if={@v.dur} class="rc-chip" title="turn duration">⏱ {@v.dur}</span>
        <span :if={@v.cost} class="rc-chip" title="turn cost">{@v.cost}</span>
        <time :if={@v.at} class="rc-at" datetime={@v.at}>{stamp(@v.at, @date)}</time>
      </header>
      <h3 :if={@v.title != ""} class="rc-t">{@v.title}</h3>
      <%= if @v.long do %>
        <details class="rc-more"><summary>more</summary><.rbody v={@v} /></details>
      <% else %>
        <.rbody v={@v} />
      <% end %>
      <footer :if={@v.results != [] or @v.session} class="rc-f">
        <a :for={r <- @v.results} :if={@v.session} class="rc-res" href={"/n/#{@v.session}/report#" <> r}>result {String.slice(r, -6, 6)}</a>
        <a :if={@v.session} class="rc-open" href={"/n/#{@v.session}/report"}>full report ›</a>
      </footer>
    </article>
    """
  end

  attr :v, :map, required: true

  defp rbody(assigns) do
    ~H"""
    <div :if={@v.rest != ""} class="md rc-b">{Md.html(@v.rest)}</div>
    <p :if={@v.waiting} class="rc-wait small muted">waiting for {@v.waiting}</p>
    <div :if={@v.commits != []} class="rc-l"><span class="rc-lk">commits</span><ul><li :for={c <- @v.commits}><code>{c}</code></li></ul></div>
    <div :if={@v.not_done != []} class="rc-l"><span class="rc-lk">not done</span><ul><li :for={t <- @v.not_done}>{t}</li></ul></div>
    <div :if={@v.next != []} class="rc-l"><span class="rc-lk">next</span><ul><li :for={t <- @v.next}>{t}</li></ul></div>
    """
  end

  defp stamp(ts, date?) do
    case DateTime.from_iso8601(to_string(ts)) do
      {:ok, dt, _} -> if date?, do: Calendar.strftime(dt, "%b %-d · %H:%M"), else: Calendar.strftime(dt, "%H:%M")
      _ -> to_string(ts)
    end
  end
end
