defmodule PoliankaWeb.NeedsLive do
  @moduledoc """
  /needs : what waits for Lili. Decisions come one at a time ("Decision 2 of 4") with the ask's own options
  and a "later" button that moves to the next one without changing anything. Below them the quick approvals
  (permission requests and spec approvals), folded to one line, with "approve all" and one "ok" per row.
  Irreversible asks (delete, publish, upload) are always decisions and never part of "approve all".
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.Attention.Needs
  alias PoliankaWeb.InboxLive

  @refresh_ms 30_000

  @impl true
  def mount(_p, _s, socket) do
    if connected?(socket), do: Process.send_after(self(), :tick, @refresh_ms)
    {:ok, socket |> assign(page_title: "Needs you", i: 0, open: false, msg: nil) |> load()}
  end

  defp load(socket) do
    case Needs.load() do
      {:ok, m} ->
        Needs.put_count(m)
        i = stay(socket.assigns, m.decide)
        assign(socket, decide: m.decide, approve: m.approve, other: m.other, error: nil, i: i)

      {:error, why} ->
        assign(socket, decide: [], approve: [], other: 0, error: why)
    end
  end

  # keep showing the same decision when the list changes under it, else the next one at the same place
  defp stay(a, decide) do
    prev = a |> Map.get(:decide, []) |> Enum.at(a.i)
    same = prev && Enum.find_index(decide, &(&1["ask"]["id"] == prev["ask"]["id"]))
    same || min(a.i, max(length(decide) - 1, 0))
  end

  @impl true
  def handle_event("answer", %{"aid" => aid, "option" => o, "tid" => tid}, socket) do
    {:noreply, socket |> assign(msg: InboxLive.answer(aid, o, tid)) |> load()}
  end

  def handle_event("later", _, socket) do
    n = max(length(socket.assigns.decide), 1)
    {:noreply, assign(socket, i: rem(socket.assigns.i + 1, n), msg: nil)}
  end

  def handle_event("toggle", _, socket), do: {:noreply, assign(socket, open: not socket.assigns.open)}

  def handle_event("ok", %{"aid" => aid}, socket), do: {:noreply, approve(socket, [aid])}

  def handle_event("approve_all", _, socket) do
    {:noreply, approve(socket, Enum.map(socket.assigns.approve, & &1["ask"]["id"]))}
  end

  @impl true
  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @refresh_ms)
    {:noreply, load(socket)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp approve(socket, aids) do
    msg = InboxLive.allow(socket.assigns.approve, aids)
    socket |> assign(msg: msg) |> load()
  end

  @doc false
  def current(decide, i), do: Enum.at(decide, i)

  defp opts(ask), do: List.wrap(ask["options"])
  defp text(nil), do: ""
  defp text(s), do: s |> to_string() |> String.slice(0, 2_500)

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :cur, current(assigns.decide, assigns.i))

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic} mainclass="attn-main" tab={:needs} needs={length(@decide) + length(@approve)}>
      <div class="attn" id="attn-needs">
        <p :if={@error} class="banner small" id="load-error">{@error}</p>
        <p :if={@msg} class="attn-msg" id="flash-msg">{@msg}</p>
        <.decision :if={@cur} cur={@cur} i={@i} n={length(@decide)} />
        <p :if={@cur == nil and @error == nil} class="attn-empty" id="empty">Nothing to decide.</p>
        <.approvals :if={@approve != []} rows={@approve} open={@open} />
        <p :if={@other > 0} class="attn-more">
          {@other} more {if @other == 1, do: "item", else: "items"} in the <a href="/inbox">Inbox</a>.
        </p>
      </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  attr :cur, :map, required: true
  attr :i, :integer, required: true
  attr :n, :integer, required: true

  defp decision(assigns) do
    ~H"""
    <section id="decision" class="attn-decision">
    <div class="attn-k">Decision {@i + 1} of {@n}</div>
    <div class="who">{@cur["node_name"]} <span class="mut">· {@cur["topic_name"]}</span></div>
    <h2 class="big">{@cur["ask"]["takeaway"]}</h2>
    <p :if={@cur["ask"]["body"] not in [nil, ""]} class="attn-body">{text(@cur["ask"]["body"])}</p>
    <div class="attn-opts">
      <button
        :for={o <- opts(@cur["ask"])}
        type="button"
        class={["opt", o["id"] == @cur["ask"]["recommended"] && "rec"]}
        phx-click="answer"
        phx-value-aid={@cur["ask"]["id"]}
        phx-value-option={o["id"]}
        phx-value-tid={@cur["topic"]}
      >
        <b>{o["label"]}</b>
        <small :if={o["consequence"] not in [nil, ""]}>{o["consequence"]}</small>
      </button>
      <button :if={@n > 1} type="button" class="opt later" phx-click="later">later</button>
    </div>
    </section>
    """
  end

  attr :rows, :list, required: true
  attr :open, :boolean, required: true

  defp approvals(assigns) do
    ~H"""
    <section id="approvals" class="attn-approvals">
    <div class="attn-bar">
      <button type="button" class="fold" phx-click="toggle" aria-expanded={to_string(@open)}>
        {if @open, do: "▾", else: "▸"} {length(@rows)} quick {if length(@rows) == 1, do: "approval", else: "approvals"}
      </button>
      <button type="button" class="pill" phx-click="approve_all" id="approve-all">approve all</button>
    </div>
    <div :if={@open} class="attn-rows">
      <div :for={it <- @rows} class="ap" id={"ap-#{it["ask"]["id"]}"}>
        <span class="who">{it["node_name"]}</span>
        <span class="what">{it["ask"]["takeaway"]}</span>
        <button type="button" class="pill" phx-click="ok" phx-value-aid={it["ask"]["id"]}>ok</button>
      </div>
    </div>
    </section>
    """
  end
end
