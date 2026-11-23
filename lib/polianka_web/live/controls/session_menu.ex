defmodule PoliankaWeb.Controls.SessionMenu do
  @moduledoc """
  A session's ⋯ menu as a sheet (port of `_session_menu.html`; right-click / long-press opening stays a JS
  concern of the sidebar owner: push an event that sets `:show` true).

  Mount: `<.live_component module={PoliankaWeb.Controls.SessionMenu} id="smenu" node={@node} show={@menu_open} />`

  Assigns:
    * `:id`      (required)
    * `:node`    (required) session row: `id, name, status ("working"|"idle"|"complete"|"stopped"|"dead"…),
                 display_status, mode, outcome, is_root, kind, has_report, topic_online`
    * `:show`    (optional, default true) dialog open
    * `:live_kids`, `:outcome` (optional) forwarded to the complete dialog
    * `:actions` (optional) Actions module, default `PoliankaWeb.Actions`
    * `:notify`  (optional) pid; gets `{:control_done, op, nid}` op in :abort | :resume | :kill | :reopen | :complete | :pause | :clear_queue | :send_now | :relaunch_root | :handoff | :rename_topic (id = topic)
    * `:on_close` (optional) JS for Close (default hides the dialog)

  Items: Open chat, Open report (has_report), ■ Stop (working + topic online → `Actions.abort`),
  ▶ Resume (stopped/dead/idle-offline non-root → `Actions.resume`), ✕ Kill (non-complete, non-root,
  not a process → `Actions.kill`), ↺ Reopen (complete → `Actions.reopen`), ✔ Mark complete…
  (non-complete → opens `CompleteDialog` inside the menu), Archive / Unarchive (complete or stopped, non-root).
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias Phoenix.LiveView.JS

  @labels %{"working" => "working", "idle" => "idle", "complete" => "complete", "stopped" => "stopped",
            "dead" => "stopped", "asking" => "waiting for you"}

  @impl true
  def mount(socket),
    do: {:ok, assign(socket, show: true, completing: false, error: nil, last: nil, renaming: false, note: nil, live_kids: [], outcome: "", notify: nil, on_close: nil)}

  @impl true
  def update(%{ack_clear: c}, socket), do: {:ok, PoliankaWeb.Ack.clear(socket, c)}

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("op", %{"op" => op}, socket) when op in ~w(abort resume kill reopen archive unarchive delete) do
    a = socket.assigns
    nid = get(a.node, :id)
    mod = actions_mod(a)
    fun = op_atom(op)

    case safe(fn -> apply(mod, fun, [nid]) end) do
      {:ok, _} ->
        if is_pid(a.notify), do: send(a.notify, {:control_done, fun, nid})
        {:noreply, assign(socket, show: false, error: nil, last: fun)}

      {:error, r} ->
        {:noreply, assign(socket, error: err_text(r))}
    end
  end

  def handle_event("op", %{"op" => op} = p, socket) when op in ~w(pause clear_queue send_now relaunch handoff) do
    a = socket.assigns
    nid = get(a.node, :id)
    mod = actions_mod(a)
    tid = get(a.node, :topic)

    {fun, call} =
      case op do
        "relaunch" -> {:relaunch_root, fn -> mod.relaunch_root(tid) end}
        "handoff" -> {:handoff, fn -> mod.handoff(nid, p["when"] || "after_task") end}
        o -> {op_atom(o), fn -> apply(mod, op_atom(o), [nid]) end}
      end

    done(socket, fun, nid, safe(call))
  end

  # manager (root) only: topic-wide ops
  def handle_event("op", %{"op" => op}, socket) when op in ~w(pause_all resume_all archive_topic) do
    a = socket.assigns
    mod = actions_mod(a)
    tid = get(a.node, :topic)

    {fun, call} =
      case op do
        "pause_all" -> {:pause_all, fn -> mod.pause_all(tid) end}
        "resume_all" -> {:pause_all, fn -> mod.pause_all(tid, resume: true) end}
        "archive_topic" -> {:archive_topic, fn -> mod.archive_topic(tid) end}
      end

    done(socket, fun, tid, safe(call))
  end

  # manager only: archive every completed session of the topic (TS archive_completed); the menu stays open with the count
  def handle_event("op", %{"op" => "archive_completed"}, socket) do
    a = socket.assigns
    tid = get(a.node, :topic)
    mod = actions_mod(a)
    mod = if function_exported?(mod, :archive_completed, 2), do: mod, else: PoliankaWeb.Actions.Extra

    case safe(fn -> mod.archive_completed(tid, []) end) do
      {:ok, r} -> {:noreply, socket |> assign(error: nil, note: PoliankaWeb.Actions.Extra.archived_text(r)) |> PoliankaWeb.Ack.later(:note)}
      {:error, r} -> {:noreply, assign(socket, error: err_text(r), note: nil)}
    end
  end

  def handle_event("rename", _p, socket), do: {:noreply, assign(socket, renaming: true, error: nil)}

  def handle_event("rename_save", %{"name" => name}, socket) do
    a = socket.assigns
    tid = get(a.node, :topic)
    done(assign(socket, renaming: false), :rename_topic, tid, safe(fn -> actions_mod(a).rename_topic(tid, name) end))
  end

  def handle_event("complete", _p, socket), do: {:noreply, assign(socket, completing: true)}
  def handle_event("close", _p, socket), do: {:noreply, assign(socket, show: false, completing: false)}

  # literal atoms: String.to_existing_atom/1 crashed the LiveView on a fresh node, before the
  # Actions module (which defines these function names) was loaded
  @ops %{"abort" => :abort, "resume" => :resume, "kill" => :kill, "reopen" => :reopen, "archive" => :archive,
         "unarchive" => :unarchive, "delete" => :delete_session, "pause" => :pause, "clear_queue" => :clear_queue, "send_now" => :send_now}
  defp op_atom(op), do: Map.fetch!(@ops, op)

  defp done(socket, fun, id, res) do
    case res do
      {:ok, _} ->
        if is_pid(socket.assigns.notify), do: send(socket.assigns.notify, {:control_done, fun, id})
        {:noreply, assign(socket, show: false, error: nil, last: fun)}

      {:error, r} ->
        {:noreply, assign(socket, error: err_text(r))}
    end
  end

  @impl true
  def render(assigns) do
    n = assigns.node
    status = to_string(get(n, :status) || "")
    ds = to_string(get(n, :display_status) || status)
    root = get(n, :is_root) in [true, 1]
    proc = get(n, :kind) == "process"

    assigns =
      assign(assigns,
        nid: get(n, :id), name: get(n, :name) || get(n, :id), status: status, mode: get(n, :mode),
        label: String.capitalize(Map.get(@labels, ds, ds)),
        can_stop: status == "working" and get(n, :topic_online) != false,
        can_resume: not root and not proc and status in ~w(stopped dead crashed offline errored failed),
        can_kill: not root and not proc and status not in ~w(complete stopped dead),
        can_reopen: not root and not proc and status == "complete",
        can_complete: not root and not proc and status != "complete",
        archived: get(n, :archived_at) not in [nil, ""],
        can_delete: not root and get(n, :archived_at) not in [nil, ""] and status in ~w(complete stopped),
        can_pause: not proc and status in ~w(working idle asking),
        can_send_now: not proc and status == "working",
        can_relaunch: root and is_binary(get(n, :topic)),
        can_rename: root and is_binary(get(n, :topic)),
        can_topic: root and is_binary(get(n, :topic)),
        root: root,
        can_archive: not root and not proc and status not in ~w(working asking),
        close: assigns.on_close || JS.push("close", target: assigns.myself),
        actions_override: Map.get(assigns, :actions)
      )

    ~H"""
    <div id={@id}>
      <dialog :if={@show and not @completing} class="cdlg smenu" id={"#{@id}-dlg"} open data-autoshow phx-hook="AutoModal" phx-window-keydown={@close} phx-key="Escape" aria-labelledby={"#{@id}-h"}>
        <div class="cdlg-body">
          <h2 id={"#{@id}-h"}><span :if={@status == "complete"} class="done-ck" aria-label="complete">✔</span> {@name}</h2>
          <p :if={@status == "complete" and get(@node, :outcome)} class="small muted">{get(@node, :outcome)}</p>
          <div class="smenu-list">
            <button id={"#{@id}-complete"} :if={@can_complete} phx-click="complete" phx-target={@myself}>✔ Mark complete…<span class="hint">done with it: stops it, keeps the chat</span></button>
            <a href={"/n/#{@nid}"}>Open chat<span class="hint">{@label}<span :if={@mode}> · {@mode}</span></span></a>
            <a :if={get(@node, :has_report) || @root} href={"/n/#{@nid}/report"}><span class="rp-ic" aria-hidden="true">📑</span> Open report<span class="hint">what it produced: results, posts, asks, commits</span></a>
            <a :if={@can_topic} id="smenu-topic-settings" href={"/t/#{get(@node, :topic)}/settings"}>⚙ Topic settings<span class="hint">let the manager run deploys and actions without a tap, delegation</span></a>
            <button :if={@can_stop} class="danger" phx-click="op" phx-value-op="abort" phx-target={@myself}>■ Stop<span class="hint">stop the current turn</span></button>
            <button :if={@can_send_now} phx-click="op" phx-value-op="send_now" phx-target={@myself}>⏭ Send now<span class="hint">end this step and run the queued messages</span></button>
            <button :if={@can_pause} phx-click="op" phx-value-op="pause" phx-target={@myself}>⏸ Pause<span class="hint">finish this step, then wait</span></button>
            <button phx-click="op" phx-value-op="clear_queue" phx-target={@myself}>⌫ Clear queue<span class="hint">drop its queued messages</span></button>
            <button :if={@status not in ~w(complete stopped dead)} phx-click="op" phx-value-op="handoff" phx-value-when="after_task" phx-target={@myself}>⇄ Handoff<span class="hint">hand off to a fresh context after this task</span></button>
            <div :if={@root} class="smenu-mp"><span class="smenu-k">Model</span>
              <.live_component module={PoliankaWeb.Controls.ModelPicker} id={"#{@id}-mp"} node={@node} actions={@actions_override} /></div>
            <button :if={@can_relaunch} phx-click="op" phx-value-op="relaunch" phx-target={@myself}>⟳ Restart manager<span class="hint">reload the manager when its turn ends</span></button>
            <button :if={@can_topic} phx-click="op" phx-value-op="pause_all" phx-target={@myself}>⏸ Pause all sessions<span class="hint">every session finishes its step, then waits</span></button>
            <button :if={@can_topic} phx-click="op" phx-value-op="resume_all" phx-target={@myself}>▶ Resume all sessions<span class="hint">let paused sessions run again</span></button>
            <button :if={@root} type="button" class="smenu-copy" data-copy={@nid}
              onclick="navigator.clipboard&&navigator.clipboard.writeText(this.dataset.copy);this.querySelector('.hint').textContent='copied '+this.dataset.copy">⧉ Copy id<span class="hint">{@nid}</span></button>
            <button :if={@can_rename and not @renaming} phx-click="rename" phx-target={@myself}>✎ Rename topic…</button>
            <form :if={@renaming} phx-submit="rename_save" phx-target={@myself} class="rename-f"><input name="name" value={get(@node, :topic_name) || ""} aria-label="New topic name" autofocus/><button class="btn">Rename</button></form>
            <button :if={@can_resume} phx-click="op" phx-value-op="resume" phx-target={@myself}>▶ Resume<span class="hint">start it again from its session file</span></button>
            <button :if={@can_reopen} phx-click="op" phx-value-op="reopen" phx-target={@myself}>↺ Reopen<span class="hint">resume it from the same session file</span></button>
            <button :if={@can_archive and not @archived} phx-click="op" phx-value-op="archive" phx-target={@myself}>🗄 Archive<span class="hint">hide it from the topic; the chat is kept</span></button>
            <button :if={@archived} phx-click="op" phx-value-op="unarchive" phx-target={@myself}>🗄 Unarchive<span class="hint">show it in the topic again</span></button>
            <button :if={@can_delete} id={"#{@id}-delete"} class="danger" phx-click="op" phx-value-op="delete" phx-target={@myself} data-confirm={"Delete #{@name} for good? Its hub data (chat, posts, asks) is removed; files on the workstation stay."}>🗑 Delete…<span class="hint">remove its hub data for good; workstation files stay</span></button>
            <button :if={@can_topic} class="danger" phx-click="op" phx-value-op="archive_topic" phx-target={@myself} data-confirm={"Archive the topic #{get(@node, :topic_name) || @name}? Its running sessions are paused first."}>🗄 Archive topic…<span class="hint">pause its sessions and hide the topic; chats are kept</span></button>
            <button :if={@can_topic} phx-click="op" phx-value-op="archive_completed" phx-target={@myself}>🗄 Archive all completed<span class="hint">hide every completed session; chats are kept</span></button>
            <button :if={@can_kill} class="danger" phx-click="op" phx-value-op="kill" phx-target={@myself} data-confirm={"Kill #{@name}? Its process stops now."}>✕ Kill<span class="hint">stop its process now, without completing it</span></button>
          </div>
          <div :if={@error} class="warn">{@error}</div>
          <div :if={assigns[:note]} class="small muted smenu-note" role="status">{assigns[:note]}</div>
          <div class="cdlg-acts"><button type="button" class="btn ghost" data-dlg-close phx-click={@close}>Close</button></div>
        </div>
      </dialog>
      <.live_component :if={@show and @completing} module={PoliankaWeb.Controls.CompleteDialog} id={"#{@id}-cmpl"}
        node={@node} live_kids={@live_kids} outcome={@outcome} actions={@actions_override} notify={@notify}
        on_close={@on_close || JS.push("close", target: @myself)} />
    </div>
    """
  end
end
