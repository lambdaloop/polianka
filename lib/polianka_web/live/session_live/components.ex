defmodule PoliankaWeb.SessionLive.Components do
  @moduledoc "Session page pieces (ports of _entry.html, _ask_card.html, _composer_mode.html, _status.html)."
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]

  @doc "DOM id of a transcript entry (stable: stream inserts with the same id update in place)."
  def entry_dom_id(e), do: "e-" <> String.replace(to_string(g(e, :entry_id) || g(e, :id)), ~r/[^A-Za-z0-9_-]/, "_")

  attr :e, :map, required: true
  attr :id, :string, required: true

  def entry(assigns) do
    e = assigns.e
    assigns = assign(assigns, kind: to_string(g(e, :kind)), text: g(e, :text) || "", tool: g(e, :tool) || %{}, ts: g(e, :ts))

    ~H"""
    <%= case @kind do %>
      <% "user" -> %>
        <div class="entry user" id={@id} data-ts={@ts}><div class="bubble">{para(@text)}</div></div>
      <% "assistant_text" -> %>
        <div class="entry assistant" id={@id} data-ts={@ts}>{para(@text)}</div>
      <% "thinking" -> %>
        <details class="entry thinking plain" id={@id} data-ts={@ts} open>
          <summary>💭 Thought for a moment <span class="tiny">({String.length(@text)} chars)</span></summary>
          <pre>{@text}</pre>
        </details>
      <% k when k in ["tool_call", "tool_result"] -> %>
        <details class={"entry tool #{tool_class(@kind, @tool)}"} id={@id} data-ts={@ts} data-call={g(@tool, :call_id)}>
          <summary>
            <span class="ticon" aria-hidden="true">{tool_icon(@kind, @tool)}</span>
            <span class="tname">{g(@tool, :name) || "tool"}</span>
            <span class="targs">{g(@tool, :args_summary) || if(@kind == "tool_call", do: @text, else: "")}</span>
          </summary>
          <pre :if={@kind == "tool_result" and @text != ""} class="tout">{@text}</pre>
        </details>
      <% "model_change" -> %>
        <div class="entry sys" id={@id} data-ts={@ts}><span class="chip">{@text}</span></div>
      <% _ -> %>
        <div class={"entry sys #{@kind}"} id={@id} data-ts={@ts}><span class="muted small">{@text}</span></div>
    <% end %>
    """
  end

  defp tool_class("tool_result", t), do: if(g(t, :is_error), do: "err", else: "ok")
  defp tool_class(_, _), do: "call"
  defp tool_icon("tool_result", t), do: if(g(t, :is_error), do: "✕", else: "✓")
  defp tool_icon(_, _), do: "›"

  @doc "Plain-text paragraphs (no markdown renderer in the Elixir hub yet)."
  def para(text) do
    assigns = %{ps: text |> to_string() |> String.split(~r/\n{2,}/, trim: true)}

    ~H"""
    <p :for={p <- @ps} style="white-space:pre-wrap">{p}</p>
    """
  end

  attr :a, :map, required: true

  def ask_card(assigns) do
    a = assigns.a
    qs = g(a, :questions) || []
    q = g(a, :question) || (qs |> List.first() |> then(&(g(&1, :question) || g(&1, :q))))
    opts = g(a, :options) || (qs |> List.first() |> then(&(g(&1, :options) || [])))
    status = to_string(g(a, :status) || "open")
    assigns = assign(assigns, id: to_string(g(a, :id)), take: g(a, :takeaway), q: q, opts: opts, status: status)

    ~H"""
    <div class={"card ask pcx #{if @status != "open", do: @status}"} id={"ask-#{@id}"} data-pc={"ask:#{@id}"}>
      <div class="meta pc-head">
        <span class="ask-kicker">{if @status == "open", do: "❓ Question", else: "✓ Question"}</span>
        <span class="pc-take">{@take}</span>
      </div>
      <div class="pc-body">
        <div class="take ask-take">{@take}</div>
        <p :if={@q && @q != @take} class="ask-q">{@q}</p>
        <div :if={@status == "open"} class="opts row">
          <button :for={o <- @opts} type="button" class="btn" phx-click="answer" phx-value-ask={@id}
            phx-value-answer={opt_label(o)}>{opt_label(o)}</button>
        </div>
        <form :if={@status == "open"} phx-submit="answer" class="ask-free row">
          <input type="hidden" name="ask" value={@id} />
          <input type="text" name="answer" placeholder="Answer in your own words…" autocomplete="off" />
          <button class="btn primary">Answer</button>
        </form>
      </div>
    </div>
    """
  end

  defp opt_label(o) when is_binary(o), do: o
  defp opt_label(o), do: to_string(g(o, :label) || g(o, :text) || g(o, :value) || inspect(o))

  attr :s, :map, required: true

  def composer_mode(assigns) do
    assigns = assign(assigns, status: to_string(g(assigns.s, :status)))

    ~H"""
    <div class="row cmode" id={"cmode-#{g(@s, :id)}"}>
      <%= if @status in ["working", "claimed"] do %>
        <span class="hint hide-phone">Send (steers the current turn) · Esc stops</span>
        <button type="button" class="btn danger" data-stop phx-click="abort" title="Stop the current turn now (Esc)">■ Stop</button>
        <button class="btn" name="as" value="follow_up" title="Queue it for after the current turn">Follow-up</button>
        <button class="btn primary" data-send name="as" value="steer" title="Send (steers the current turn)">Send</button>
      <% else %>
        <span class="hint hide-phone">Ctrl+Enter to send</span>
        <button class="btn primary" data-send name="as" value="send" title="Send (Ctrl+Enter)">Send</button>
      <% end %>
    </div>
    """
  end
end
