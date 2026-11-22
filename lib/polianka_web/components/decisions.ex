defmodule PoliankaWeb.Components.Decisions do
  @moduledoc """
  Top-bar Decisions control: a compact count of OPEN decisions (the page's own asks, and on the
  topic manager's page every session's asks), opening a list oldest first. Each item can be
  answered in place (the same `ask_card`, so buttons send the same "answer" event to the page) or
  jumps to its inline card in the transcript (`#cask-<id>`).

  Pure function component, no JS: a `<details>` popover, a full-width sheet on phones
  (priv/static/decisions.css). Renders nothing when there is nothing open.
  """
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]

  attr :open, :list, default: [], doc: "open asks, any order (sorted oldest first here)"
  attr :names, :map, default: %{}, doc: "session id → name, for the asking session's label"
  attr :nid, :string, default: nil, doc: "the page's session: its own asks get no label"
  attr :tid, :any, default: nil

  def chip(assigns) do
    open =
      assigns.open
      |> List.wrap()
      |> Enum.filter(&(to_string(g(&1, :status) || "open") == "open"))
      |> Enum.uniq_by(&to_string(g(&1, :id)))
      |> Enum.sort_by(&to_string(g(&1, :created) || g(&1, :created_at) || g(&1, :ts) || ""))

    assigns = assign(assigns, items: open, n: length(open))

    ~H"""
    <details :if={@n > 0} class="dec" id="decisions" data-n={@n} phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <summary class="dec-chip" title={"#{@n} open decision#{if @n != 1, do: "s"}, oldest first"}>
        <span class="dec-dot"></span><span class="dec-lbl">Decisions</span><b class="dec-n">{@n}</b>
      </summary>
      <div class="dec-pop" role="dialog" aria-label="Open decisions">
        <div class="dec-head tiny muted">{@n} open · oldest first</div>
        <ol class="dec-list">
          <li :for={a <- @items} class="dec-item" id={"dec-#{g(a, :id)}"}>
            <div class="dec-meta tiny muted">
              <span :if={from(a, @names, @nid)} class="dec-from">{from(a, @names, @nid)}</span>
              <span class="dec-age">{age(a)}</span>
              <a class="dec-jump" href={"#cask-#{g(a, :id)}"} title="Jump to the card in the chat">Jump ↓</a>
            </div>
            <PoliankaWeb.SessionLive.Components.ask_card a={a} tid={@tid} dom="dask" />
          </li>
        </ol>
      </div>
    </details>
    """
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
