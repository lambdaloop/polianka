defmodule PoliankaWeb.LooseLive do
  @moduledoc """
  /loose : open sessions Lili put time into and has not been back to, as an expandable list. One line each
  (name, topic, time since the last visit, the session's own status line) and a tick that marks the session
  complete in one tap, with an undo toast. Expanded: the next step and what it left undone (each with
  "pick up", a draft for a new session she sends herself), and her last typed words there.

  Below the list, folded: sessions that say they are finished and only wait to be marked complete, and the
  sessions she never opened (not loose ends). Nothing is completed automatically.
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.Attention.{Groups, Loose, Needs}
  alias PoliankaWeb.HomeLive.Pages

  @toast_ms 12_000
  @refresh_ms 30_000

  @impl true
  def mount(_p, _s, socket) do
    socket =
      assign(socket,
        page_title: "Loose ends",
        topic: "",
        open: MapSet.new(),
        detail: %{},
        hidden: MapSet.new(),
        draft: nil,
        toast: nil,
        msg: nil,
        show_fin: false,
        show_never: false
      )

    if connected?(socket), do: Process.send_after(self(), :tick, @refresh_ms)
    {:ok, socket |> load()}
  end

  defp load(socket) do
    topic = socket.assigns.topic
    m = Loose.build(socket.assigns.side, topic: if(topic == "", do: nil, else: topic))

    assign(socket,
      m: m,
      count: Needs.count(),
      lines: headlines(m.loose ++ m.finished)
    )
  end

  # a session without a status line of its own shows its newest report headline
  defp headlines(rows) do
    tids = rows |> Enum.reject(& &1.line) |> Enum.map(& &1.topic) |> Enum.uniq()

    for tid <- tids, {:ok, rs} <- [Pages.read(:table, [tid, "reports"])], r <- rs, into: %{} do
      {r["session"], r["result"] || r["title"]}
    end
    |> Map.reject(fn {_, v} -> v in [nil, ""] end)
  end

  @impl true
  def handle_event("topic", %{"topic" => t}, socket),
    do: {:noreply, socket |> assign(topic: t, open: MapSet.new()) |> load()}

  def handle_event("expand", %{"id" => id}, socket), do: {:noreply, toggle(socket, id)}
  def handle_event("done", %{"id" => id}, socket), do: {:noreply, complete(socket, [id])}

  def handle_event("done_all", _, socket),
    do: {:noreply, complete(socket, Enum.map(socket.assigns.m.finished, & &1.id))}

  def handle_event("undo", _, %{assigns: %{toast: %{ids: ids}}} = socket), do: {:noreply, undo(socket, ids)}
  def handle_event("undo", _, socket), do: {:noreply, socket}
  def handle_event("pick", %{"id" => id, "text" => text}, socket), do: {:noreply, pick(socket, id, text)}
  def handle_event("cancel", _, socket), do: {:noreply, assign(socket, draft: nil)}

  def handle_event("start", %{"text" => text}, %{assigns: %{draft: %{tid: tid}}} = socket),
    do: {:noreply, start(socket, tid, text)}

  def handle_event("start", _, socket), do: {:noreply, socket}

  def handle_event("fold", %{"w" => "fin"}, socket),
    do: {:noreply, assign(socket, show_fin: not socket.assigns.show_fin)}

  def handle_event("fold", %{"w" => "never"}, socket),
    do: {:noreply, assign(socket, show_never: not socket.assigns.show_never)}

  defp toggle(socket, id) do
    %{open: open, detail: detail} = socket.assigns

    if MapSet.member?(open, id) do
      assign(socket, open: MapSet.delete(open, id))
    else
      assign(socket, open: MapSet.put(open, id), detail: Map.put_new_lazy(detail, id, fn -> Loose.detail(id) end))
    end
  end

  defp undo(socket, ids) do
    errs = for id <- ids, {:error, e} <- [Pages.action(:reopen, [id, []])], do: Pages.format_err(e)
    hidden = Enum.reduce(ids, socket.assigns.hidden, &MapSet.delete(&2, &1))
    msg = if errs == [], do: nil, else: "Could not undo: #{hd(errs)}"
    socket |> assign(toast: nil, hidden: hidden, msg: msg) |> load()
  end

  defp pick(socket, id, text) do
    row = Enum.find(socket.assigns.m.loose, %{name: "", topic: nil}, &(&1.id == id))
    assign(socket, draft: %{id: id, tid: row.topic, text: "Pick up from #{row.name}: #{text}"})
  end

  defp start(socket, tid, text) do
    case Pages.action(:spawn, [tid, text, []]) do
      {:ok, _} -> assign(socket, draft: nil, msg: "Session started.")
      {:error, e} -> assign(socket, msg: "Could not start: #{Pages.format_err(e)}")
    end
  end

  @impl true
  def handle_info({:toast_off, ref}, %{assigns: %{toast: %{ref: ref}}} = socket),
    do: {:noreply, assign(socket, toast: nil)}

  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @refresh_ms)
    {:noreply, load(socket)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  # completes each session in turn; the ones that worked leave the list at once and can be undone together
  defp complete(socket, ids) do
    rows = socket.assigns.m.loose ++ socket.assigns.m.finished
    {ok, bad} = Enum.split_with(ids, &match?({:ok, _}, Pages.action(:complete, [&1, [children: "keep"]])))
    names = for id <- ok, r <- rows, r.id == id, do: r.name
    ref = make_ref()
    Process.send_after(self(), {:toast_off, ref}, @toast_ms)

    socket
    |> assign(
      hidden: Enum.reduce(ok, socket.assigns.hidden, &MapSet.put(&2, &1)),
      toast: toast(names, ok, ref),
      msg: if(bad == [], do: nil, else: "Could not complete #{length(bad)}.")
    )
  end

  defp toast([], _, _), do: nil
  defp toast([n], ids, ref), do: %{text: "#{n} marked complete", ids: ids, ref: ref}
  defp toast(ns, ids, ref), do: %{text: "#{length(ns)} sessions marked complete", ids: ids, ref: ref}

  defp visible(rows, hidden), do: Enum.reject(rows, &MapSet.member?(hidden, &1.id))
  defp now, do: System.os_time(:second)
  defp stale?(r), do: Loose.stale?(r, now())
  defp clip(s, n), do: s |> to_string() |> String.slice(0, n)

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        loose: visible(assigns.m.loose, assigns.hidden),
        finished: visible(assigns.m.finished, assigns.hidden),
        groups: Groups.split(assigns.m.topics)
      )

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic} mainclass="attn-main" tab={:loose}>
      <div class="attn" id="attn-loose">
        <form class="attn-pick" id="pick-form" phx-change="topic">
          <select name="topic" id="topic-pick" aria-label="Topic">
            <option value="" selected={@topic == ""}>all topics</option>
            <optgroup :for={{label, ts} <- @groups} label={label}>
              <option :for={t <- ts} value={t.id} selected={@topic == t.id}>{t.name}</option>
            </optgroup>
          </select>
          <span class="attn-count">{length(@loose)} open</span>
        </form>
        <p :if={@msg} class="attn-msg" id="flash-msg">{@msg}</p>
        <p :if={@loose == []} class="attn-empty" id="empty">No loose ends.</p>
        <.row :for={r <- @loose} r={r} open={MapSet.member?(@open, r.id)} detail={@detail[r.id]} draft={@draft} line={r.line || @lines[r.id] || "no status yet"} />
        <.finished_fold :if={@finished != []} rows={@finished} show={@show_fin} />
        <.never_fold :if={@m.never != []} rows={@m.never} show={@show_never} />
        <div :if={@toast} class="attn-toast" id="toast">
          {@toast.text} <button type="button" phx-click="undo" id="undo">undo</button>
        </div>
      </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  attr :r, :map, required: true
  attr :open, :boolean, required: true
  attr :detail, :map, default: nil
  attr :draft, :map, default: nil
  attr :line, :string, required: true

  defp row(assigns) do
    ~H"""
    <div class={["le", @open && "open"]} id={"le-#{@r.id}"}>
    <div class="lh">
      <button type="button" class="lt" phx-click="expand" phx-value-id={@r.id} aria-expanded={to_string(@open)}>
        <span class="caret">{if @open, do: "▾", else: "▸"}</span>
        <b class="nm">{@r.name}</b>
        <span class="tp">· {@r.topic_name}</span>
        <span class={["age", stale?(@r) && "old"]}>{Loose.age(@r.last, now())}</span>
      </button>
      <button type="button" class="ck" phx-click="done" phx-value-id={@r.id} title="Mark complete" aria-label={"Mark #{@r.name} complete"}>✓</button>
    </div>
    <div class="ls">{@line}</div>
    <div :if={@open} class="lx">
      <.step :for={t <- @detail.next} kind="next" text={t} id={@r.id} />
      <.step :for={t <- @detail.undone} kind="left undone" text={t} id={@r.id} />
      <div :if={@r.typed_msg} class="it">
        <div><span class="k">you last wrote</span><div class="q">{clip(@r.typed_msg.text, 400)}</div></div>
      </div>
      <div :if={@detail.next == [] and @detail.undone == [] and @r.typed_msg == nil} class="it mut">
        Nothing more recorded.
      </div>
      <div class="it"><a class="pill" href={@r.href}>open session</a></div>
      <form :if={@draft && @draft.id == @r.id} class="draft" id="draft-form" phx-submit="start">
        <textarea name="text" rows="3">{@draft.text}</textarea>
        <div><button type="submit" class="pill">start</button> <button type="button" class="pill" phx-click="cancel">cancel</button></div>
      </form>
    </div>
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :show, :boolean, required: true

  defp finished_fold(assigns) do
    ~H"""
    <div class="attn-fold" id="finished">
    <button type="button" class="fold" phx-click="fold" phx-value-w="fin">
      {if @show, do: "▾", else: "▸"} {length(@rows)} say they are finished and only wait for you to mark them complete
    </button>
    <div :if={@show}>
      <div :for={r <- @rows} class="le fin" id={"fin-#{r.id}"}>
        <div class="lh">
          <a class="lt" href={r.href}><b class="nm">{r.name}</b> <span class="tp">· {r.topic_name}</span></a>
          <button type="button" class="ck" phx-click="done" phx-value-id={r.id} aria-label={"Mark #{r.name} complete"}>✓ complete</button>
        </div>
      </div>
      <button type="button" class="pill" phx-click="done_all" id="complete-all">complete all {length(@rows)}</button>
    </div>
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :show, :boolean, required: true

  defp never_fold(assigns) do
    ~H"""
    <div class="attn-fold" id="never">
    <button type="button" class="fold" phx-click="fold" phx-value-w="never">
      {if @show, do: "▾", else: "▸"} show {length(@rows)} never opened
    </button>
    <p :if={@show} class="attn-never">
      <span :for={r <- @rows}><a href={r.href}>{r.name}</a> <span class="mut">· {r.topic_name}</span></span>
    </p>
    </div>
    """
  end

  attr :kind, :string, required: true
  attr :text, :string, required: true
  attr :id, :string, required: true

  defp step(assigns) do
    ~H"""
    <div class="it">
      <div><span class="k">{@kind}</span><br />{@text}</div>
      <button type="button" class="pill" phx-click="pick" phx-value-id={@id} phx-value-text={@text}>pick up</button>
    </div>
    """
  end
end
