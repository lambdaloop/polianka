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
    * `:notify`  (optional) pid; gets `{:control_done, op, nid}` op in :abort | :resume | :kill | :reopen | :complete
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
    do: {:ok, assign(socket, show: true, completing: false, error: nil, last: nil, live_kids: [], outcome: "", notify: nil, on_close: nil)}

  @impl true
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("op", %{"op" => op}, socket) when op in ~w(abort resume kill reopen archive unarchive) do
    a = socket.assigns
    nid = get(a.node, :id)
    mod = actions_mod(a)
    fun = String.to_existing_atom(op)

    case safe(fn -> apply(mod, fun, [nid]) end) do
      {:ok, _} ->
        if is_pid(a.notify), do: send(a.notify, {:control_done, fun, nid})
        {:noreply, assign(socket, show: false, error: nil, last: fun)}

      {:error, r} ->
        {:noreply, assign(socket, error: err_text(r))}
    end
  end

  def handle_event("complete", _p, socket), do: {:noreply, assign(socket, completing: true)}
  def handle_event("close", _p, socket), do: {:noreply, assign(socket, show: false, completing: false)}

  @impl true
  def render(assigns) do
    n = assigns.node
    status = to_string(get(n, :status) || "")
    ds = to_string(get(n, :display_status) || status)
    root = get(n, :is_root) == true
    proc = get(n, :kind) == "process"

    assigns =
      assign(assigns,
        nid: get(n, :id), name: get(n, :name) || get(n, :id), status: status, mode: get(n, :mode),
        label: String.capitalize(Map.get(@labels, ds, ds)),
        can_stop: status == "working" and get(n, :topic_online) != false,
        can_resume: not root and not proc and status in ~w(stopped dead crashed offline),
        can_kill: not root and not proc and status not in ~w(complete stopped dead),
        can_reopen: not root and not proc and status == "complete",
        can_complete: not root and not proc and status != "complete",
        archived: get(n, :archived_at) not in [nil, ""],
        can_archive: not root and status in ~w(complete stopped),
        close: assigns.on_close || JS.push("close", target: assigns.myself),
        actions_override: Map.get(assigns, :actions)
      )

    ~H"""
    <div id={@id}>
      <dialog :if={@show and not @completing} class="cdlg smenu" id={"#{@id}-dlg"} open data-autoshow aria-labelledby={"#{@id}-h"}>
        <div class="cdlg-body">
          <h2 id={"#{@id}-h"}><span :if={@status == "complete"} class="done-ck" aria-label="complete">✔</span> {@name}</h2>
          <p :if={@status == "complete" and get(@node, :outcome)} class="small muted">{get(@node, :outcome)}</p>
          <div class="smenu-list">
            <a href={"/n/#{@nid}"}>Open chat<span class="hint">{@label}<span :if={@mode}> · {@mode}</span></span></a>
            <a :if={get(@node, :has_report)} href={"/n/#{@nid}/report"}><span class="rp-ic" aria-hidden="true">📑</span> Open report<span class="hint">what it produced: results, posts, asks, commits</span></a>
            <button :if={@can_stop} class="danger" phx-click="op" phx-value-op="abort" phx-target={@myself}>■ Stop<span class="hint">stop the current turn</span></button>
            <button :if={@can_resume} phx-click="op" phx-value-op="resume" phx-target={@myself}>▶ Resume<span class="hint">start it again from its session file</span></button>
            <button :if={@can_reopen} phx-click="op" phx-value-op="reopen" phx-target={@myself}>↺ Reopen<span class="hint">resume it from the same session file</span></button>
            <button :if={@can_complete} phx-click="complete" phx-target={@myself}>✔ Mark complete…<span class="hint">done with it: stops it, keeps the chat</span></button>
            <button :if={@can_archive and not @archived} phx-click="op" phx-value-op="archive" phx-target={@myself}>🗄 Archive<span class="hint">hide it from the topic; the chat is kept</span></button>
            <button :if={@archived} phx-click="op" phx-value-op="unarchive" phx-target={@myself}>🗄 Unarchive<span class="hint">show it in the topic again</span></button>
            <button :if={@can_kill} class="danger" phx-click="op" phx-value-op="kill" phx-target={@myself} data-confirm={"Kill #{@name}? Its process stops now."}>✕ Kill<span class="hint">stop its process now, without completing it</span></button>
          </div>
          <div :if={@error} class="warn">{@error}</div>
          <div class="cdlg-acts"><button type="button" class="btn ghost" data-dlg-close phx-click={@close}>Close</button></div>
        </div>
      </dialog>
      <.live_component :if={@show and @completing} module={PoliankaWeb.Controls.CompleteDialog} id={"#{@id}-cmpl"}
        node={@node} live_kids={@live_kids} outcome={@outcome} actions={@actions_override} notify={@notify}
        on_close={JS.push("close", target: @myself)} />
    </div>
    """
  end
end
