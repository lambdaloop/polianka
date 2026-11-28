defmodule PoliankaWeb.Controls.TopicOps do
  @moduledoc """
  Topic-level rename undo, merge and move-folder, inside a manager's ⋯ menu. Every change starts with a
  preview card (the plan and any blockers); Confirm re-checks the plan hash, so a changed topic refuses.

  Mount: `<.live_component module={PoliankaWeb.Controls.TopicOps} id="tops" tid={tid} actions={nil} />`
  The menu's topic is the one merged away (the source); the typed topic is the one that keeps everything.
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers

  @slow 300_000

  @impl true
  def mount(socket), do: {:ok, assign(socket, kind: nil, preview: nil, error: nil, note: nil)}

  @impl true
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("open", %{"kind" => kind}, socket) when kind in ~w(merge move undo_merge),
    do: {:noreply, assign(socket, kind: kind, preview: nil, error: nil, note: nil)}

  def handle_event("open", %{"kind" => "undo_rename"}, socket), do: preview(socket, "undo_rename", nil)
  def handle_event("open", %{"kind" => "undo_move"}, socket), do: apply_undo(socket, :move)
  def handle_event("cancel", _p, socket), do: {:noreply, assign(socket, kind: nil, preview: nil, error: nil)}
  def handle_event("preview", %{"arg" => arg}, socket), do: preview(socket, socket.assigns.kind, String.trim(arg))
  def handle_event("confirm", _p, %{assigns: %{preview: %{} = pv}} = socket), do: confirm(socket, pv)
  def handle_event("confirm", _p, socket), do: {:noreply, socket}
  def handle_event("undo_merge", %{"arg" => arg}, socket), do: apply_undo(socket, {:merge, String.trim(arg)})

  defp preview(socket, kind, arg) do
    a = socket.assigns
    mod = actions_mod(a)
    res = safe(fn -> run_preview(mod, kind, a.tid, arg) end, @slow)

    case res do
      {:ok, %{"plan" => plan, "hash" => hash}} ->
        {:noreply, assign(socket, kind: kind, preview: %{plan: plan, hash: hash, arg: arg}, error: nil)}

      {:error, r} ->
        {:noreply, assign(socket, error: err_text(r))}
    end
  end

  defp run_preview(mod, "undo_rename", tid, _),
    do: with({:ok, r} <- mod.undo_rename_preview(tid), do: {:ok, %{"plan" => stringify(r.plan), "hash" => r.hash}})

  defp run_preview(mod, "merge", tid, arg), do: with({:ok, to} <- resolve(arg), do: mod.topic_merge_preview(to, tid))
  defp run_preview(mod, "move", tid, arg), do: mod.topic_move_preview(tid, arg)

  # a topic id or its (slug) name
  defp resolve(arg) do
    with {:ok, ts} <- PoliankaWeb.Read.topics() do
      case Enum.find(ts, &(&1.id == arg or &1.name == arg)) do
        nil -> {:error, "no topic called #{arg}"}
        t -> {:ok, t.id}
      end
    end
  end

  defp confirm(socket, %{plan: plan, hash: hash, arg: arg}) do
    a = socket.assigns
    mod = actions_mod(a)
    kind = a.kind

    res =
      safe(
        fn ->
          case kind do
            "undo_rename" -> mod.undo_rename(a.tid, hash)
            "merge" -> with({:ok, to} <- resolve(arg), do: mod.topic_merge(to, a.tid, hash))
            "move" -> mod.topic_move(a.tid, plan["to"], hash)
          end
        end,
        @slow
      )

    finish(socket, res, "#{kind} done")
  end

  defp apply_undo(socket, :move) do
    a = socket.assigns
    finish(socket, safe(fn -> actions_mod(a).topic_move_undo(a.tid) end, @slow), "move undone")
  end

  # the menu's topic may be either side of the merge: try both directions
  defp apply_undo(socket, {:merge, ref}) do
    a = socket.assigns
    mod = actions_mod(a)

    res =
      safe(
        fn ->
          with {:ok, other} <- resolve(ref) do
            case mod.topic_merge_undo(a.tid, other) do
              {:error, :not_merged} -> mod.topic_merge_undo(other, a.tid)
              r -> r
            end
          end
        end,
        @slow
      )

    finish(socket, res, "merge undone")
  end

  defp finish(socket, {:ok, _}, note), do: {:noreply, assign(socket, kind: nil, preview: nil, error: nil, note: note)}

  defp finish(socket, {:error, {:blocked, b}}, _),
    do: {:noreply, assign(socket, error: "blocked: #{Enum.join(b, ", ")}")}

  defp finish(socket, {:error, r}, _), do: {:noreply, assign(socket, error: err_text(r))}

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="tops">
      <button type="button" phx-click="open" phx-value-kind="merge" phx-target={@myself}>⇉ Merge into another topic…<span class="hint">move this topic's history into another one; undoable</span></button>
      <button type="button" phx-click="open" phx-value-kind="move" phx-target={@myself}>📁 Move topic folder…<span class="hint">rename the folder on disk; undoable</span></button>
      <button type="button" phx-click="open" phx-value-kind="undo_rename" phx-target={@myself}>↶ Undo last rename</button>
      <button type="button" phx-click="open" phx-value-kind="undo_move" phx-target={@myself} data-confirm="Move the folder back?">↶ Undo folder move</button>
      <button type="button" phx-click="open" phx-value-kind="undo_merge" phx-target={@myself}>↶ Undo a merge…</button>
      <form :if={@kind in ~w(merge move)} phx-submit="preview" phx-target={@myself} class="rename-f">
        <input name="arg" aria-label={if @kind == "merge", do: "Target topic", else: "New folder path"}
          placeholder={if @kind == "merge", do: "topic name or id", else: "/absolute/new/path"} autofocus />
        <button class="btn">Preview</button>
      </form>
      <form :if={@kind == "undo_merge"} phx-submit="undo_merge" phx-target={@myself} class="rename-f">
        <input name="arg" aria-label="Other topic of the merge" placeholder="the other topic's name or id" autofocus />
        <button class="btn">Undo merge</button>
      </form>
      <div :if={@preview} class="tops-card small">
        <div :for={{k, v} <- Enum.sort(Map.delete(@preview.plan, "blockers"))}><span class="muted">{k}</span> {inspect(v)}</div>
        <div :for={b <- @preview.plan["blockers"] || []} class="warn">blocked: {b}</div>
        <button class="btn" phx-click="confirm" phx-target={@myself} disabled={(@preview.plan["blockers"] || []) != []}>Confirm</button>
        <button class="btn ghost" phx-click="cancel" phx-target={@myself}>Cancel</button>
        <span class="muted">plan {@preview.hash}</span>
      </div>
      <div :if={@error} class="warn">{@error}</div>
      <div :if={@note} class="small muted" role="status">{@note}</div>
    </div>
    """
  end
end
