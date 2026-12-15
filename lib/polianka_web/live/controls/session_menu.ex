defmodule PoliankaWeb.Controls.SessionMenu do
  @moduledoc """
  A session's ⋯ menu as a sheet; the topic's manager (root) shows the topic menu instead. The sidebar
  topic row ⋯ and the topic page ⋯ both open this one menu on the manager node, so they list the same items.

  Mount: `<.live_component module={PoliankaWeb.Controls.SessionMenu} id="smenu" node={@node} show={@menu_open} />`

  Assigns:
    * `:id`      (required)
    * `:node`    (required) session row: `id, name, status ("working"|"idle"|"complete"|"stopped"|"dead"…),
                 display_status, mode, outcome, is_root, kind, topic, topic_name, topic_online`
    * `:show`    (optional, default true) dialog open
    * `:live_kids`, `:outcome` (optional) forwarded to the complete dialog
    * `:actions` (optional) Actions module, default `PoliankaWeb.Actions`
    * `:notify`  (optional) pid; gets `{:control_done, op, nid}` op in :abort | :resume | :kill | :reopen | :complete
      | :archive | :unarchive | :delete_session | :send_now | :relaunch_root | :archive_topic | :rename_topic | :where_to
      | :rename_session | :undo_session_rename
      (id = topic for the topic ops)
    * `:on_close` (optional) JS for Close (default hides the dialog)

  Topic menu (7): Rename topic, Topic settings, Model, Where to (one sentence, up to 140 characters, saved with
  `PoliankaWeb.SidebarPrefs.set_note/2`), Restart manager, Move folder… (`MoveBrowser`), Merge or undo… (`TopicOps`), Archive topic….
  Session menu (at most 8, by state, plus Rename session / Undo rename): Mark complete…, Stop, Send now, Resume, Reopen, Archive / Unarchive,
  Delete…, Kill.
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias Phoenix.LiveView.JS
  alias PoliankaWeb.SidebarPrefs

  @impl true
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         show: true,
         completing: false,
         error: nil,
         last: nil,
         renaming: false,
         where: false,
         note: nil,
         live_kids: [],
         outcome: "",
         notify: nil,
         on_close: nil
       )}

  @impl true
  def update(%{ack_clear: c}, socket), do: {:ok, PoliankaWeb.Ack.clear(socket, c)}

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("op", %{"op" => op}, socket) do
    a = socket.assigns
    nid = get(a.node, :id)
    {fun, id, call} = plan(op, actions_mod(a), nid, get(a.node, :topic))
    done(socket, fun, id, safe(call))
  end

  def handle_event("rename", _p, socket), do: {:noreply, assign(socket, renaming: true, where: false, error: nil)}

  def handle_event("rename_save", %{"name" => name}, socket) do
    a = socket.assigns
    tid = get(a.node, :topic)
    done(assign(socket, renaming: false), :rename_topic, tid, safe(fn -> actions_mod(a).rename_topic(tid, name) end))
  end

  def handle_event("srename_" <> what, p, socket), do: srename(what, p, socket)

  def handle_event("where", _p, socket), do: {:noreply, assign(socket, where: true, renaming: false, error: nil)}

  def handle_event("where_save", %{"text" => text}, socket) do
    tid = to_string(get(socket.assigns.node, :topic))

    case SidebarPrefs.set_note(tid, text) do
      {:error, _} -> {:noreply, assign(socket, error: "Could not save; try again")}
      _prefs -> done(assign(socket, where: false), :where_to, tid, {:ok, tid})
    end
  end

  def handle_event("complete", _p, socket), do: {:noreply, assign(socket, completing: true)}
  def handle_event("close", _p, socket), do: {:noreply, assign(socket, show: false, completing: false)}

  # a refused session rename keeps the form open beside its error line
  defp srename("save", %{"name" => name}, socket) do
    a = socket.assigns
    nid = get(a.node, :id)

    case safe(fn -> actions_mod(a).rename_session(nid, name) end) do
      {:ok, _} = ok -> done(assign(socket, renaming: false), :rename_session, nid, ok)
      {:error, r} -> {:noreply, assign(socket, error: err_text(r), renaming: true)}
    end
  end

  defp srename("undo", _p, socket) do
    a = socket.assigns
    nid = get(a.node, :id)
    done(socket, :undo_session_rename, nid, safe(fn -> actions_mod(a).undo_session_rename(nid) end))
  end

  @simple_ops ~w(abort resume kill reopen archive unarchive delete send_now)

  defp plan(op, mod, nid, _tid) when op in @simple_ops,
    do: {op_atom(op), nid, fn -> apply(mod, op_atom(op), [nid]) end}

  # manager (root) only: topic-wide ops
  defp plan("relaunch", mod, nid, tid), do: {:relaunch_root, nid, fn -> mod.relaunch_root(tid) end}
  defp plan("archive_topic", mod, _nid, tid), do: {:archive_topic, tid, fn -> mod.archive_topic(tid) end}
  # an item this menu no longer has (a stale page from before the redesign): say so instead of crashing
  defp plan(_op, _mod, nid, _tid), do: {:unknown, nid, fn -> {:error, "that action is no longer in this menu"} end}

  # literal atoms: String.to_existing_atom/1 crashed the LiveView on a fresh node, before the
  # Actions module (which defines these function names) was loaded
  @ops %{
    "abort" => :abort,
    "resume" => :resume,
    "kill" => :kill,
    "reopen" => :reopen,
    "archive" => :archive,
    "unarchive" => :unarchive,
    "delete" => :delete_session,
    "send_now" => :send_now
  }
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

  defp view(assigns) do
    n = assigns.node
    root = get(n, :is_root) in [true, 1]
    topic? = root and is_binary(get(n, :topic))

    assigns
    |> assign(flags(n, root))
    |> assign(
      nid: get(n, :id),
      name: if(topic?, do: get(n, :topic_name), else: nil) || get(n, :name) || get(n, :id),
      topic?: topic?,
      root: root,
      where_note: if(topic?, do: where_note(get(n, :topic))),
      close: assigns.on_close || JS.push("close", target: assigns.myself),
      actions_override: Map.get(assigns, :actions)
    )
  end

  defp flags(n, root) do
    status = to_string(get(n, :status) || "")
    sess? = not root and get(n, :kind) != "process"
    archived = not root and get(n, :archived_at) not in [nil, ""]
    working = not root and status == "working"

    [
      status: status,
      archived: archived,
      can_stop: working and get(n, :topic_online) != false,
      can_send_now: working and get(n, :kind) != "process",
      can_delete: archived and status in ~w(complete stopped)
    ] ++ session_flags(sess?, status)
  end

  defp session_flags(sess?, status) do
    [
      can_resume: sess? and status in ~w(paused stopped dead crashed offline errored failed),
      can_kill: sess? and status not in ~w(complete stopped dead),
      can_reopen: sess? and status == "complete",
      can_complete: sess? and status != "complete",
      can_archive: sess? and status not in ~w(working asking)
    ]
  end

  defp where_note(tid), do: SidebarPrefs.topic_view(SidebarPrefs.get(), to_string(tid)).note

  @impl true
  def render(assigns) do
    assigns = view(assigns)

    ~H"""
    <div id={@id}>
      <dialog :if={@show and not @completing} class="cdlg smenu" id={"#{@id}-dlg"} open data-autoshow phx-hook="AutoModal" phx-window-keydown={@close} phx-key="Escape" aria-labelledby={"#{@id}-h"}>
        <div class="cdlg-body">
          <h2 id={"#{@id}-h"}><span :if={@status == "complete"} class="done-ck" aria-label="complete">✔</span> {@name}</h2>
          <p :if={@status == "complete" and get(@node, :outcome)} class="small muted">{get(@node, :outcome)}</p>
          <.topic_items :if={@topic?} {assigns} />
          <.items :if={not @topic?} {assigns} />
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

  # the topic menu: exactly these 8 items, in this order
  defp topic_items(assigns) do
    ~H"""
      <div class="smenu-list smenu-topic">
        <h3 class="smenu-h">Topic</h3>
        <button :if={not @renaming} data-mi="rename" id={"#{@id}-rename"} phx-click="rename" phx-target={@myself}>✎ Rename topic<span class="hint">{@name}</span></button>
        <form :if={@renaming} data-mi="rename" phx-submit="rename_save" phx-target={@myself} class="rename-f"><input name="name" value={get(@node, :topic_name) || ""} aria-label="New topic name" autofocus/><button class="btn">Rename</button></form>
        <a data-mi="settings" id="smenu-topic-settings" href={"/t/#{get(@node, :topic)}/settings"}>⚙ Topic settings<span class="hint">access, delegation, what the manager may do without a tap</span></a>
        <div class="smenu-mp" data-mi="model"><span class="smenu-k">◇ Model</span>
          <.live_component module={PoliankaWeb.Controls.ModelPicker} id={"#{@id}-mp"} dom={"#{@id}-mp"} node={@node} actions={@actions_override} /></div>
        <button :if={not @where} data-mi="where" id={"#{@id}-where"} phx-click="where" phx-target={@myself}>✎ Where to<span class="hint">{@where_note || "one sentence on where this goes next"}</span></button>
        <form :if={@where} data-mi="where" phx-submit="where_save" phx-target={@myself} class="rename-f where-f"><input name="text" value={@where_note || ""} maxlength="140" autocomplete="off" placeholder="One sentence; blank removes it" aria-label="Where to" autofocus/><button class="btn">Save</button></form>
        <button data-mi="relaunch" id={"#{@id}-relaunch"} phx-click="op" phx-value-op="relaunch" phx-target={@myself}>⟳ Restart manager<span class="hint">reload the manager when its turn ends</span></button>
        <hr class="smenu-sep"/>
        <details class="smenu-mv" data-mi="move"><summary>📁 Move folder…<span class="hint">where its files live</span></summary>
          <.live_component module={PoliankaWeb.Controls.MoveBrowser} id={"#{@id}-mv"} tid={get(@node, :topic)} actions={@actions_override} /></details>
        <details class="smenu-tops" data-mi="tops"><summary>⇉ Merge or undo…<span class="hint">into another topic, or undo a change</span></summary>
          <.live_component module={PoliankaWeb.Controls.TopicOps} id={"#{@id}-tops"} tid={get(@node, :topic)} actions={@actions_override} /></details>
        <hr class="smenu-sep"/>
        <button data-mi="archive_topic" id={"#{@id}-archive-topic"} class="danger" phx-click="op" phx-value-op="archive_topic" phx-target={@myself} data-confirm={"Archive the topic #{@name}? Its running sessions are paused first."}>🗄 Archive topic…<span class="hint">pause its sessions and hide the topic; chats are kept</span></button>
      </div>
    """
  end

  # a session's menu: at most 8 items, the ones that fit its state
  defp items(assigns) do
    ~H"""
      <div class="smenu-list">
        <button :if={not @renaming and not @root} data-mi="srename" id={"#{@id}-srename"} phx-click="rename" phx-target={@myself}>✎ Rename session<span class="hint">{@name}; the old name keeps reaching it</span></button>
        <form :if={@renaming and not @root} data-mi="srename" id={"#{@id}-srename-f"} phx-submit="srename_save" phx-target={@myself} class="rename-f"><input name="name" value={get(@node, :name) || ""} maxlength="64" autocomplete="off" aria-label="New session name" autofocus/><button class="btn">Rename</button></form>
        <button :if={get(@node, :renamed) && not @root} data-mi="srename_undo" id={"#{@id}-srename-undo"} phx-click="srename_undo" phx-target={@myself}>↶ Undo rename<span class="hint">back to {get(get(@node, :renamed), :from)}</span></button>
        <button id={"#{@id}-complete"} :if={@can_complete} data-mi="complete" phx-click="complete" phx-target={@myself}>✔ Mark complete…<span class="hint">done with it: stops it, keeps the chat</span></button>
        <button :if={@can_stop} data-mi="stop" class="danger" phx-click="op" phx-value-op="abort" phx-target={@myself}>■ Stop<span class="hint">stop the current turn</span></button>
        <button :if={@can_send_now} data-mi="send_now" phx-click="op" phx-value-op="send_now" phx-target={@myself}>⏭ Send now<span class="hint">end this step and run the queued messages</span></button>
        <button :if={@can_resume} data-mi="resume" phx-click="op" phx-value-op="resume" phx-target={@myself}>▶ Resume<span class="hint">start it again from its session file</span></button>
        <button :if={@can_reopen} data-mi="reopen" phx-click="op" phx-value-op="reopen" phx-target={@myself}>↺ Reopen<span class="hint">resume it from the same session file</span></button>
        <button :if={@can_archive and not @archived} data-mi="archive" phx-click="op" phx-value-op="archive" phx-target={@myself}>🗄 Archive<span class="hint">hide it from the topic; the chat is kept</span></button>
        <button :if={@archived} data-mi="unarchive" phx-click="op" phx-value-op="unarchive" phx-target={@myself}>🗄 Unarchive<span class="hint">show it in the topic again</span></button>
        <button :if={@can_delete} data-mi="delete" id={"#{@id}-delete"} class="danger" phx-click="op" phx-value-op="delete" phx-target={@myself} data-confirm={"Delete #{@name} for good? Its hub data (chat, posts, asks) is removed; files on the workstation stay."}>🗑 Delete…<span class="hint">remove its hub data for good; workstation files stay</span></button>
        <button :if={@can_kill} data-mi="kill" class="danger" phx-click="op" phx-value-op="kill" phx-target={@myself} data-confirm={"Kill #{@name}? Its process stops now."}>✕ Kill<span class="hint">stop its process now, without completing it</span></button>
      </div>
    """
  end
end
