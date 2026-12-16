defmodule PoliankaWeb.Controls.MoveBrowser do
  @moduledoc """
  The Move folder popup of the topic menu: one path at the top (the folder shown), a folder browser under it (tap a
  folder to enter it, ↑ for its parent, New folder), and one button, Move here, which always applies to the path at
  the top. An existing folder there is simply used (nothing on disk moves, topics may share it); a New folder there
  is where the topic's folder moves to. A small "type a path" link opens a path field that moves the browser.

  A block is one plain red line. A destination outside the topic's write access sends one access card instead (the
  change runs after approval). After the change a small toast says where the folder is, with Undo. The change runs
  in the background: a move still running after the cap says so and offers Check again; nothing fails silently.

  Mount (inside the topic menu):
  `<.live_component module={PoliankaWeb.Controls.MoveBrowser} id="mv" tid={tid} actions={nil} />`
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias PoliankaWeb.Controls.TopicOpsText, as: Text

  # a folder listing or a check reads the disk only; the move itself may copy across a slow disk
  @look 15_000
  @slow 300_000

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       data: nil,
       new: nil,
       making: false,
       typing: false,
       error: nil,
       retry: nil,
       state: nil,
       done: nil,
       waiting: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    if socket.assigns.data, do: {:ok, socket}, else: {:ok, go(socket, nil)}
  end

  @impl true
  def handle_event(_ev, _p, %{assigns: %{state: s}} = socket) when s in [:moving, :requesting, :undoing],
    do: {:noreply, socket}

  def handle_event("cd", %{"path" => path}, socket), do: {:noreply, go(socket, path)}

  def handle_event("up", _p, %{assigns: %{data: %{"parent" => up}}} = socket) when is_binary(up),
    do: {:noreply, go(socket, up)}

  def handle_event("up", _p, socket), do: {:noreply, socket}
  def handle_event("mkdir", _p, socket), do: {:noreply, assign(socket, making: true, error: nil)}
  def handle_event("mkdir_cancel", _p, socket), do: {:noreply, assign(socket, making: false)}
  def handle_event("mkdir_save", %{"folder" => f}, socket), do: {:noreply, mkdir(socket, String.trim(f))}
  def handle_event("drop_new", _p, socket), do: {:noreply, assign(socket, new: nil, error: nil)}
  def handle_event("typing", _p, socket), do: {:noreply, assign(socket, typing: not socket.assigns.typing)}
  def handle_event("path", %{"path" => p}, socket), do: {:noreply, path(socket, String.trim(p))}
  def handle_event("go", _p, socket), do: move_here(socket)
  def handle_event("retry", _p, socket), do: retry(socket)
  def handle_event("check", _p, socket), do: {:noreply, check(socket)}
  def handle_event("undo", _p, %{assigns: %{state: :moved}} = socket), do: undo(socket)
  def handle_event("undo", _p, socket), do: {:noreply, socket}
  def handle_event("again", _p, socket), do: {:noreply, go(assign(socket, state: nil, done: nil), nil)}

  @impl true
  def handle_async(how, {:ok, res}, socket), do: done(socket, how, res)
  def handle_async(how, {:exit, r}, socket), do: done(socket, how, {:error, {:exit, r}})

  defp mkdir(socket, f) do
    if f in ["", ".", ".."] or String.contains?(f, ["/", "\\", <<0>>]),
      do: assign(socket, error: "A folder name, without slashes."),
      else: assign(socket, making: false, new: f, error: nil)
  end

  # the path field opens that folder in the browser (a folder that is not there yet becomes the New folder)
  defp path(socket, ""), do: socket

  defp path(socket, p) do
    full = Path.expand(p)

    cond do
      not String.starts_with?(p, ["/", "~"]) ->
        assign(socket, error: "A full path, like ~/projects/#{Path.basename(p)}.")

      full == "/" ->
        go(socket, "/")

      true ->
        go_or_new(go(socket, full), full)
    end
  end

  # a typed folder that is not there yet: its parent, with the rest as the New folder
  defp go_or_new(%{assigns: %{data: %{"dir" => full, "exists" => false}}} = socket, full),
    do: assign(go(socket, Path.dirname(full)), new: Path.basename(full))

  defp go_or_new(socket, _full), do: socket

  # open a folder (nil: where the topic's folder is now)
  defp go(socket, dir) do
    a = socket.assigns

    case safe(fn -> actions_mod(a).topic_move_browse(a.tid, dir, others: a.data && a.data["others"]) end, @look) do
      {:ok, d} -> assign(socket, data: d, new: nil, making: false, error: nil, retry: nil)
      {:error, r} -> assign(socket, error: "The folder list did not load: #{why(r)}", retry: {:go, dir})
    end
  end

  # Move here: always the path shown at the top
  defp here(%{data: %{"dir" => dir}, new: new}) when is_binary(new) and new != "", do: Path.join(dir, new)
  defp here(%{data: %{"dir" => dir}}) when is_binary(dir), do: dir
  defp here(_a), do: nil

  defp move_here(socket) do
    a = socket.assigns

    with to when is_binary(to) <- here(a),
         {:ok, %{"plan" => p, "hash" => h}} <- safe(fn -> actions_mod(a).topic_move_preview(a.tid, to) end, @look) do
      cond do
        p["blockers"] != [] -> {:noreply, assign(socket, error: blocked(p), retry: nil)}
        p["needs_access"] -> run(socket, :request, p, h)
        true -> run(socket, :move, p, h)
      end
    else
      nil -> {:noreply, socket}
      {:error, r} -> {:noreply, assign(socket, error: "Could not check that folder: #{why(r)}", retry: :go)}
      other -> {:noreply, assign(socket, error: "Could not check that folder: #{why(other)}", retry: :go)}
    end
  end

  defp blocked(%{"blockers" => ["same_folder" | _]}), do: "The topic's folder is already here."

  defp blocked(%{"blockers" => ["live_sessions" | _]} = p),
    do: "Open sessions (#{Enum.join(p["live_sessions"] || [], ", ")}) stop a move here: pick a folder that exists."

  defp blocked(p), do: Enum.map_join(p["blockers"], " ", &Text.blocker(&1, p))

  defp run(socket, how, p, h) do
    a = socket.assigns
    mod = actions_mod(a)

    call =
      if how == :move,
        do: fn -> mod.topic_move(a.tid, p["to"], h) end,
        else: fn -> mod.topic_move_request(a.tid, p["to"], h) end

    st = if how == :move, do: :moving, else: :requesting
    later(assign(socket, state: st, done: p, error: nil, retry: nil), how, call)
  end

  defp undo(socket) do
    a = socket.assigns

    later(assign(socket, state: :undoing, error: nil, retry: nil), :undo, fn ->
      actions_mod(a).topic_move_undo(a.tid)
    end)
  end

  defp retry(%{assigns: %{retry: {:go, dir}}} = socket), do: {:noreply, go(socket, dir)}
  defp retry(%{assigns: %{retry: :undo}} = socket), do: undo(socket)

  defp retry(%{assigns: %{retry: how}} = socket) when how in [:go, :move, :request],
    do: move_here(assign(socket, state: nil))

  defp retry(socket), do: {:noreply, socket}

  # a move past the cap runs on: look where the folder is now
  defp check(%{assigns: %{waiting: {how, to}}} = socket) do
    a = socket.assigns

    case safe(fn -> actions_mod(a).topic_move_browse(a.tid, nil, []) end, @look) do
      {:ok, %{"folder" => ^to}} when how == :move -> assign(socket, state: :moved, error: nil)
      {:ok, %{"folder" => ^to}} -> assign(socket, state: :undone, error: nil)
      {:ok, _} -> assign(socket, error: "Not there yet. Check again in a moment.")
      {:error, r} -> assign(socket, error: "Could not look: #{why(r)}")
    end
  end

  defp check(socket), do: socket

  # run `fun` without holding the page: a task when connected (the result comes back to handle_async), inline in tests
  defp later(socket, how, fun) do
    if connected?(socket),
      do: {:noreply, start_async(socket, how, fn -> safe(fun, @slow) end)},
      else: handle_async(how, {:ok, safe(fun, @slow)}, socket)
  end

  defp done(socket, :move, {:ok, _}), do: {:noreply, assign(socket, state: :moved, error: nil, retry: nil)}
  defp done(socket, :undo, {:ok, _}), do: {:noreply, assign(socket, state: :undone, error: nil, retry: nil)}
  defp done(socket, :request, {:ok, r}), do: {:noreply, assign(socket, state: {:sent, get(r, :route)}, error: nil)}

  defp done(socket, how, {:error, :still_running}) when how in [:move, :undo] do
    p = socket.assigns.done
    {:noreply, assign(socket, state: :still, waiting: {how, if(how == :move, do: p["to"], else: p["from"])})}
  end

  defp done(socket, how, {:error, :plan_changed}),
    do: {:noreply, assign(socket, state: nil, error: "The folder changed since the check: try again.", retry: how)}

  defp done(socket, _how, {:error, {:blocked, b}}),
    do: {:noreply, assign(socket, state: nil, error: blocked(%{socket.assigns.done | "blockers" => b}))}

  defp done(socket, how, res) do
    st = if how == :undo, do: :moved, else: nil
    {:noreply, assign(socket, state: st, error: "#{failed(how)}: #{why(res)}", retry: how)}
  end

  defp failed(:move), do: "Not moved"
  defp failed(:undo), do: "Not undone"
  defp failed(:request), do: "The access card was not sent"

  defp why({:error, r}), do: why(r)
  defp why({:error, _code, %{"detail" => d}}), do: why(d)
  defp why({:exit, _}), do: "it stopped unexpectedly; nothing was half done, try again."
  defp why({:rename_failed, r}), do: "the folder could not be renamed (#{inspect(r)})."
  defp why(:nothing_to_undo), do: "there is nothing to undo."
  defp why(r) when is_binary(r), do: r
  defp why(r), do: err_text(r)

  @impl true
  def render(assigns) do
    assigns = assign(assigns, to: here(assigns), d: assigns.data || %{})

    ~H"""
    <div class={["mvb", is_atom(@state) && @state && "mvb-#{@state}"]} id={@id}>
      <.toast :if={@state not in [nil, :moving, :requesting]} state={@state} done={@done} error={@error} id={@id} myself={@myself} />
      <div :if={@state in [nil, :moving, :requesting]} class="mvb-body">
        <div class="mvb-at">
          <code id={"#{@id}-at"} title={@to}>{Text.short(@to)}<span :if={@new} class="mvb-newtag">new</span></code>
          <button type="button" class="linkb mvb-type" id={"#{@id}-type"} phx-click="typing" phx-target={@myself}>{if @typing, do: "hide path", else: "type a path"}</button>
        </div>
        <form :if={@typing} class="mvb-to" phx-submit="path" phx-target={@myself}>
          <input id={"#{@id}-path"} name="path" value={Text.short(@to)} autocomplete="off" spellcheck="false"
            autocapitalize="off" placeholder="~/projects/somewhere" aria-label="Path"/>
          <button class="btn sm">Go</button>
        </form>
        <.browser d={@d} new={@new} making={@making} myself={@myself} id={@id} />
        <div :if={@error} class="mvb-err" role="alert">{@error}</div>
        <div class="cdlg-acts mvb-acts">
          <button :if={@retry} type="button" class="btn ghost" id={"#{@id}-retry"} phx-click="retry" phx-target={@myself}>Retry</button>
          <button type="button" class="btn primary" id={"#{@id}-go"} phx-click="go" phx-target={@myself}
            disabled={is_nil(@to) or @state != nil}>{go_label(@state)}</button>
        </div>
      </div>
    </div>
    """
  end

  defp go_label(:moving), do: "Moving…"
  defp go_label(:requesting), do: "Asking…"
  defp go_label(_s), do: "Move here"

  defp browser(assigns) do
    ~H"""
    <ul class="mvb-list">
      <li :if={@d["parent"]}>
        <button type="button" class="mvb-dir mvb-up" id={"#{@id}-up"} phx-click="up" phx-target={@myself} aria-label="Up one folder">↑ ..</button>
      </li>
      <li :if={@new}>
        <button type="button" class="mvb-dir mvb-newdir" phx-click="drop_new" phx-target={@myself} title="Drop the new folder">📁 {@new} <span class="hint">new · ✕</span></button>
      </li>
      <li :for={f <- if(@new, do: [], else: @d["folders"] || [])}>
        <button type="button" class={["mvb-dir", f["tag"]]} phx-click="cd" phx-value-path={f["path"]}
          phx-target={@myself}>📁 {f["name"]}<span :if={tag(f["tag"])} class="hint">{tag(f["tag"])}</span></button>
      </li>
      <li :if={is_nil(@new) and (@d["folders"] || []) == []} class="small muted mvb-empty">No folders inside.</li>
      <li :if={is_nil(@new)}>
        <button :if={not @making} type="button" class="mvb-new" id={"#{@id}-mkdir"} phx-click="mkdir" phx-target={@myself}>+ New folder</button>
        <form :if={@making} class="rename-f mvb-newf" phx-submit="mkdir_save" phx-target={@myself}>
          <input name="folder" autocomplete="off" placeholder="New folder name" aria-label="New folder name" autofocus/>
          <button class="btn sm">Add</button><button type="button" class="btn sm ghost" phx-click="mkdir_cancel" phx-target={@myself}>Cancel</button>
        </form>
      </li>
    </ul>
    """
  end

  defp tag("own"), do: "this topic"
  defp tag("other"), do: "another topic"
  defp tag(_), do: nil

  defp toast(assigns) do
    assigns = assign(assigns, at: assigns.done && assigns.done["to"], from: assigns.done && assigns.done["from"])

    ~H"""
    <div class="mvb-toast" role="status">
      <span :if={@state in [:moved, :undoing]}>Folder now <code>{Text.short(@at)}</code></span>
      <span :if={@state == :undone}>Back at <code>{Text.short(@from)}</code></span>
      <span :if={@state == :still}>Still moving; it runs on.</span>
      <span :if={match?({:sent, _}, @state)}>Sent to {who(@state)}: it moves when allowed.</span>
      <button :if={@state in [:moved, :undoing]} type="button" class="linkb" id={"#{@id}-undo"} phx-click="undo"
        phx-target={@myself} disabled={@state == :undoing}>Undo</button>
      <button :if={@state == :still} type="button" class="linkb" id={"#{@id}-check"} phx-click="check" phx-target={@myself}>Check again</button>
      <button :if={@state in [:undone]} type="button" class="linkb" phx-click="again" phx-target={@myself}>Pick again</button>
      <div :if={@error} class="mvb-err" role="alert">{@error}</div>
    </div>
    """
  end

  defp who({:sent, "manager"}), do: "your manager"
  defp who(_), do: Polianka.Human.ui()
end
