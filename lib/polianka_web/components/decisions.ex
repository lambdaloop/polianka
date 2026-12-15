defmodule PoliankaWeb.Components.Decisions do
  @moduledoc """
  Top-bar Decisions control: a compact count of OPEN decisions (the page's own asks, and on the
  topic manager's page every session's asks), opening a list oldest first. Each item can be
  answered in place (the same `ask_card`, so buttons send the same "answer" event to the page) or
  jumps to its card on the page: the chat card (`#cask-<id>`), or on a session's own page its open
  ask under the transcript (`#ask-<id>`).

  Pure function component, no JS: a `<details>` popover, a full-width sheet on phones
  (priv/static/decisions.css). Renders nothing when there is nothing open.
  """
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]

  attr :open, :list, default: [], doc: "open asks, any order (sorted oldest first here)"
  attr :names, :map, default: %{}, doc: "session id → name, for the asking session's label"
  attr :nid, :string, default: nil, doc: "the page's session: its own asks get no label"
  attr :tid, :any, default: nil
  attr :root, :boolean, default: false, doc: "topic manager's page: every ask is a chat card"

  def chip(assigns) do
    open =
      assigns.open
      |> List.wrap()
      |> Enum.filter(&(to_string(g(&1, :status) || "open") == "open"))
      |> Enum.uniq_by(&to_string(g(&1, :id)))
      |> Enum.sort_by(&to_string(g(&1, :created) || g(&1, :created_at) || g(&1, :ts) || ""))

    {quiet, urgent} = Enum.split_with(open, &fyi?/1)
    assigns = assign(assigns, items: urgent, quiet: quiet, n: length(urgent), nq: length(quiet))

    ~H"""
    <details :if={@n + @nq > 0} class="dec" id="decisions" data-n={@n} data-nq={@nq} phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <summary class="dec-chip" title={"#{@n} open decision#{if @n != 1, do: "s"}, #{@nq} open question#{if @nq != 1, do: "s"} (not urgent), oldest first"}>
        <span :if={@n > 0} class="dec-dot"></span><span class="dec-lbl">Decisions</span><b :if={@n > 0} class="dec-n">{@n}</b><span :if={@nq > 0} class="dec-nq muted tiny" title="open questions, not urgent">+{@nq}</span>
      </summary>
      <div class="dec-pop" role="dialog" aria-label="Open decisions">
        <div class="dec-head tiny muted">{@n} open · oldest first</div>
        <ol class="dec-list">
          <.dec_item :for={a <- @items} a={a} names={@names} nid={@nid} tid={@tid} root={@root} />
        </ol>
        <details :if={@nq > 0} class="dec-quiet muted" id="dec-quiet">
          <summary class="tiny">Open questions · {@nq}</summary>
          <div class="tiny muted dec-hint">not urgent — the session keeps going meanwhile</div>
          <ol class="dec-list">
            <.dec_item :for={a <- @quiet} a={a} names={@names} nid={@nid} tid={@tid} root={@root} class="dec-fyi" />
          </ol>
        </details>
      </div>
    </details>
    """
  end

  attr :a, :map, required: true
  attr :names, :map, default: %{}
  attr :nid, :string, default: nil
  attr :tid, :any, default: nil
  attr :root, :boolean, default: false
  attr :class, :string, default: nil

  defp dec_item(assigns) do
    ~H"""
    <li class={["dec-item", @class]} id={"dec-#{g(@a, :id)}"}>
      <div class="dec-meta tiny muted">
        <span :if={from(@a, @names, @nid)} class="dec-from">{from(@a, @names, @nid)}</span>
        <span class="dec-age">{age(@a)}</span>
        <a class="dec-jump" href={jump(@a, @nid, @root)} title="Jump to the card in the chat">Jump ↓</a>
      </div>
      <PoliankaWeb.SessionLive.Components.ask_card a={@a} tid={@tid} dom="dask" />
    </li>
    """
  end

  @doc "B33: a non-blocking ask (blocking false / priority fyi) is an open question, not urgent."
  def fyi?(a), do: g(a, :blocking) in [false, 0, "0", "false"] or to_string(g(a, :priority)) == "fyi"

  @doc "Where Jump ↓ goes: a session's own open ask sits under its transcript, every other one is a chat card."
  def jump(a, nid, root) do
    node = to_string(g(a, :node) || g(a, :session) || "")
    own = not root and (node == "" or node == to_string(nid))
    if own, do: "#ask-#{g(a, :id)}", else: "#cask-#{g(a, :id)}"
  end

  @doc false
  def from(a, names, nid) do
    node = to_string(g(a, :node) || g(a, :session) || "")

    cond do
      node == "" or node == to_string(nid) -> nil
      true -> Map.get(names, node) || node
    end
  end

  @doc false
  def age(a) do
    with s when is_binary(s) <- g(a, :created) || g(a, :created_at) || g(a, :ts),
         {:ok, dt, _} <- DateTime.from_iso8601(s) do
      secs = DateTime.diff(DateTime.utc_now(), dt)

      cond do
        secs < 60 -> "just now"
        secs < 3600 -> "#{div(secs, 60)} min ago"
        secs < 86_400 -> "#{div(secs, 3600)} h ago"
        true -> "#{div(secs, 86_400)} d ago"
      end
    else
      _ -> ""
    end
  end
end
