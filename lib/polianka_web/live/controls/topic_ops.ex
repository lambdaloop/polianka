defmodule PoliankaWeb.Controls.TopicOps do
  @moduledoc """
  The topic menu's "Merge, move or undo…": merge into a topic (type-ahead over the topic list), move to a folder
  (`PoliankaWeb.Controls.MoveBrowser`), and one Undo list (last rename, folder move, past merges). Every change starts
  with a preview in plain words; Confirm stays off while the plan is blocked and re-checks the plan hash, so a topic
  that changed since the preview refuses.

  Mount: `<.live_component module={PoliankaWeb.Controls.TopicOps} id="tops" tid={tid} actions={nil} />`
  (`topics:` a topic summary list for tests; default `PoliankaWeb.Read.topics/0`).
  The menu's topic is the one merged away (the source); the picked topic is the one that keeps everything.
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias PoliankaWeb.Controls.TopicOpsText, as: Text

  @slow 300_000
  @max_hits 8

  @impl true
  def mount(socket),
    do: {:ok, assign(socket, kind: nil, preview: nil, error: nil, note: nil, q: "", topics: nil, merges: [])}

  @impl true
  def update(%{done_note: note}, socket), do: {:ok, assign(socket, kind: nil, preview: nil, error: nil, note: note)}
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("open", %{"kind" => "merge"}, socket),
    do: {:noreply, assign(reset(socket, "merge"), topics: socket.assigns.topics || load_topics())}

  def handle_event("open", %{"kind" => "move"}, socket), do: {:noreply, reset(socket, "move")}

  def handle_event("open", %{"kind" => "undo"}, socket),
    do: {:noreply, assign(reset(socket, "undo"), merges: load_merges(socket.assigns))}

  def handle_event("cancel", _p, socket), do: {:noreply, reset(socket, nil)}
  def handle_event("merge_q", %{"q" => q}, socket), do: {:noreply, assign(socket, q: q, preview: nil, error: nil)}
  def handle_event("merge_pick", %{"id" => id}, socket), do: preview(socket, "merge", id)

  def handle_event("merge_go", %{"q" => q}, socket) do
    socket = assign(socket, q: q)

    case pick(socket.assigns, q) do
      nil -> {:noreply, assign(socket, preview: nil, error: "no topic called #{String.trim(q)}")}
      t -> preview(socket, "merge", to_string(get(t, :id)))
    end
  end

  def handle_event("undo_rename", _p, socket), do: preview(assign(socket, kind: "undo"), "undo_rename", nil)
  def handle_event("undo_move", _p, socket), do: apply_undo(socket, :move)
  def handle_event("undo_merge", %{"id" => id}, socket), do: apply_undo(socket, {:merge, id})
  def handle_event("confirm", _p, %{assigns: %{preview: %{} = pv}} = socket), do: confirm(socket, pv)
  def handle_event("confirm", _p, socket), do: {:noreply, socket}

  defp reset(socket, kind), do: assign(socket, kind: kind, preview: nil, error: nil, note: nil, q: "")

  defp load_topics do
    case safe(fn -> PoliankaWeb.Read.topics() end) do
      {:ok, ts} when is_list(ts) -> ts
      _ -> []
    end
  end

  defp load_merges(a) do
    mod = actions_mod(a)

    with true <- function_exported?(mod, :topic_merges, 2),
         list when is_list(list) <- mod.topic_merges(a.tid, []) do
      list
    else
      _ -> []
    end
  end

  defp tname(t), do: get(t, :slug) || get(t, :name) || get(t, :title) || get(t, :id)

  # the topics whose name or id holds the typed text (any case), newest first; this topic is left out
  @doc false
  def hits(topics, tid, q) do
    q = String.downcase(String.trim(to_string(q)))

    (topics || [])
    |> Enum.reject(&(to_string(get(&1, :id)) == to_string(tid)))
    |> Enum.filter(fn t -> q == "" or Enum.any?([tname(t), get(t, :id)], &(&1 && contains?(&1, q))) end)
    |> Enum.take(@max_hits)
  end

  defp contains?(s, q), do: String.contains?(String.downcase(to_string(s)), q)

  # Enter: the topic with exactly that name or id, else the first suggestion
  defp pick(a, q) do
    l = String.downcase(String.trim(q))
    ts = hits(a.topics, a.tid, q)

    exact =
      Enum.find(ts, &(String.downcase(to_string(tname(&1))) == l or String.downcase(to_string(get(&1, :id))) == l))

    if l == "", do: nil, else: exact || List.first(ts)
  end

  defp preview(socket, kind, arg) do
    a = socket.assigns
    mod = actions_mod(a)

    case safe(fn -> run_preview(mod, kind, a.tid, arg) end, @slow) do
      {:ok, %{} = r} ->
        pv = %{plan: stringify(get(r, :plan)), hash: get(r, :hash), arg: arg, kind: kind}
        {:noreply, assign(socket, preview: pv, error: nil, q: q_after(a, kind, arg))}

      {:error, r} ->
        {:noreply, assign(socket, error: err_text(r), preview: nil)}
    end
  end

  defp q_after(a, "merge", id), do: tname(Enum.find(a.topics || [], &(to_string(get(&1, :id)) == id)) || %{id: id})
  defp q_after(a, _kind, _arg), do: a.q

  defp run_preview(mod, "undo_rename", tid, _), do: mod.undo_rename_preview(tid)
  defp run_preview(mod, "merge", tid, to), do: mod.topic_merge_preview(to, tid)

  defp confirm(socket, %{hash: hash, arg: arg, kind: kind}) do
    a = socket.assigns
    mod = actions_mod(a)

    call =
      case kind do
        "undo_rename" -> fn -> mod.undo_rename(a.tid, hash) end
        "merge" -> fn -> mod.topic_merge(arg, a.tid, hash) end
      end

    finish(socket, safe(call, @slow), if(kind == "merge", do: "Merged.", else: "Rename undone."))
  end

  defp apply_undo(socket, :move) do
    a = socket.assigns
    finish(socket, safe(fn -> actions_mod(a).topic_move_undo(a.tid) end, @slow), "Folder move undone.")
  end

  # the menu's topic may be either side of the merge: try both directions
  defp apply_undo(socket, {:merge, other}) do
    a = socket.assigns
    mod = actions_mod(a)

    res =
      safe(
        fn ->
          case mod.topic_merge_undo(a.tid, other) do
            {:error, :not_merged} -> mod.topic_merge_undo(other, a.tid)
            r -> r
          end
        end,
        @slow
      )

    finish(socket, res, "Merge undone.")
  end

  defp finish(socket, {:ok, _}, note), do: {:noreply, assign(reset(socket, nil), note: note)}

  defp finish(socket, {:error, :plan_changed}, _),
    do: {:noreply, assign(socket, preview: nil, error: "The topic changed since the preview: preview it again.")}

  defp finish(socket, {:error, {:blocked, b}}, _),
    do: {:noreply, assign(socket, error: Enum.map_join(b, " ", &Text.blocker/1))}

  defp finish(socket, {:error, r}, _), do: {:noreply, assign(socket, error: err_text(r))}

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(_), do: %{}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="tops">
      <div class="tops-tabs" role="tablist">
        <button :for={{k, label} <- [{"merge", "⇉ Merge into a topic"}, {"move", "📁 Move to folder"}, {"undo", "↶ Undo"}]}
          type="button" role="tab" id={"#{@id}-tab-#{k}"} aria-selected={to_string(@kind == k)} class={["tops-tab", @kind == k && "on"]}
          phx-click="open" phx-value-kind={k} phx-target={@myself}>{label}</button>
      </div>
      <.merge :if={@kind == "merge"} {assigns} />
      <.live_component :if={@kind == "move"} module={PoliankaWeb.Controls.MoveBrowser} id={"#{@id}-mv"} tid={@tid}
        actions={assigns[:actions]} parent={@id} target={@myself} />
      <.undo :if={@kind == "undo"} {assigns} />
      <.plan_card :if={@preview} preview={@preview} myself={@myself} />
      <div :if={@error} class="warn">{@error}</div>
      <div :if={@note} class="small muted" role="status">{@note}</div>
    </div>
    """
  end

  defp merge(assigns) do
    assigns = assign(assigns, hits: hits(assigns.topics, assigns.tid, assigns.q))

    ~H"""
    <form class="tops-merge" phx-change="merge_q" phx-submit="merge_go" phx-target={@myself}>
      <input id={"#{@id}-q"} name="q" value={@q} autocomplete="off" aria-label="Topic to merge into"
        placeholder="Type a topic name or id" phx-debounce="150" autofocus />
      <ul :if={@hits != [] and is_nil(@preview)} class="tops-hits" role="listbox">
        <li :for={t <- @hits}>
          <button type="button" role="option" phx-click="merge_pick" phx-value-id={get(t, :id)} phx-target={@myself}>
            <span class="tops-hit-n"><%= for {s, m} <- Text.marks(tname(t), @q) do %><mark :if={m}>{s}</mark><span :if={!m}>{s}</span><% end %></span>
            <span class="hint">{hit_sub(t)}</span>
          </button>
        </li>
      </ul>
      <button :if={is_nil(@preview)} class="btn">Preview merge</button>
    </form>
    """
  end

  # "t_01… · working · last active 2 h ago"
  defp hit_sub(t) do
    ago = PoliankaWeb.HomeLive.Pages.ago(get(t, :updated_at))
    parts = [get(t, :id), get(t, :status), get(t, :archived) == true && "archived", ago != "" && "last active #{ago}"]
    parts |> Enum.filter(&(&1 not in [nil, false, ""])) |> Enum.join(" · ")
  end

  defp undo(assigns) do
    ~H"""
    <div class="tops-undo smenu-list">
      <button type="button" phx-click="undo_rename" phx-target={@myself}>↶ Undo last rename<span class="hint">preview first</span></button>
      <button type="button" phx-click="undo_move" phx-target={@myself} data-confirm="Move the folder back?">↶ Undo folder move<span class="hint">puts the folder back where it was</span></button>
      <button :for={m <- @merges} type="button" phx-click="undo_merge" phx-value-id={get(m, :id)} phx-target={@myself}
        data-confirm={"Split #{get(m, :name) || get(m, :id)} out of this topic again?"}>↶ Undo merge of {get(m, :name) || get(m, :id)}<span class="hint">it was merged into this topic</span></button>
      <p :if={@merges == []} class="small muted">No merges into this topic to undo.</p>
    </div>
    """
  end

  defp plan_card(assigns) do
    assigns = assign(assigns, plan: assigns.preview.plan, blockers: assigns.preview.plan["blockers"] || [])

    ~H"""
    <div class="tops-card small">
      <ul class="tops-lines"><li :for={l <- Text.lines(@plan)}>{l}</li></ul>
      <div :for={b <- @blockers} class="warn">{Text.blocker(b, @plan)}</div>
      <div class="row">
        <button class="btn" phx-click="confirm" phx-target={@myself} disabled={@blockers != []}>Confirm</button>
        <button class="btn ghost" phx-click="cancel" phx-target={@myself}>Cancel</button>
      </div>
    </div>
    """
  end
end
