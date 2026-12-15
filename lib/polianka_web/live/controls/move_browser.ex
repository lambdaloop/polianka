defmodule PoliankaWeb.Controls.MoveBrowser do
  @moduledoc """
  The Move folder dialog of the topic menu, small enough for a phone: where the folder is now, one path field for
  where it goes (type a path, or pick a folder below: shortcuts, Up, filter, New folder here), one plain line saying
  what will happen, the few blocks in plain words (a file already there, inside its own folder, sessions
  running), then Move folder. Use this folder (or typing an existing folder) points the topic at a folder that
  already exists, shared with other topics or not: nothing on disk moves, so open sessions don't block it.

  The move runs in the background with a visible state: Moving…, then Moved with an Undo button right there, or the
  error with Retry. A move still running after the cap says so and offers Check again, which looks at where the
  folder is now: nothing is stuck and nothing fails silently. A destination outside the topic's write access shows
  Needs access, and the button becomes Request access & move (one access card; the move runs after approval).

  Mount (inside `PoliankaWeb.Controls.TopicOps`):
  `<.live_component module={PoliankaWeb.Controls.MoveBrowser} id="mv" tid={tid} actions={nil} parent="tops" target={cid} />`
  `target` gets Cancel and Close.
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias PoliankaWeb.Controls.TopicOpsText, as: Text

  # a folder listing or a preview reads the disk only; the move itself may copy across a slow disk
  @look 15_000
  @slow 300_000

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       data: nil,
       filter: "",
       name: nil,
       making: false,
       preview: nil,
       error: nil,
       retry: nil,
       note: nil,
       sent: false,
       state: nil,
       moved: nil,
       waiting: nil,
       target: nil,
       parent: nil,
       use: nil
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

  def handle_event("use", _p, %{assigns: %{data: %{"dir" => dir}}} = socket),
    do: {:noreply, plan(assign(socket, use: dir, error: nil))}

  def handle_event("filter", %{"filter" => f}, socket), do: {:noreply, assign(socket, filter: f)}
  def handle_event("mkdir", _p, socket), do: {:noreply, assign(socket, making: true, error: nil)}
  def handle_event("mkdir_cancel", _p, socket), do: {:noreply, assign(socket, making: false)}
  def handle_event("mkdir_save", %{"folder" => f}, socket), do: {:noreply, mkdir(socket, String.trim(f))}
  def handle_event("path", %{"path" => p}, socket), do: {:noreply, path(socket, String.trim(p))}
  def handle_event("confirm", _p, socket), do: run(socket, :move)
  def handle_event("request", _p, socket), do: run(socket, :request)
  def handle_event("retry", _p, socket), do: retry(socket)
  def handle_event("check", _p, socket), do: {:noreply, check(socket)}
  def handle_event("undo", _p, %{assigns: %{state: :moved}} = socket), do: undo(socket)
  def handle_event("undo", _p, socket), do: {:noreply, socket}

  @impl true
  def handle_async(how, {:ok, res}, socket), do: done(socket, how, res)
  def handle_async(how, {:exit, r}, socket), do: done(socket, how, {:error, {:exit, r}})

  defp mkdir(socket, f) do
    if f in ["", ".", ".."] or String.contains?(f, ["/", "\\", <<0>>]),
      do: assign(socket, error: "A folder name, without slashes."),
      else: go(assign(socket, making: false), Path.join(socket.assigns.data["dir"], f))
  end

  # the path field: a full path (~ allowed) is the destination itself; its folder opens in the browser below
  defp path(socket, "") do
    assign(socket, preview: nil, name: nil, use: nil, error: nil)
  end

  defp path(socket, p) do
    full = Path.expand(p)
    socket = assign(socket, use: nil)

    cond do
      not String.starts_with?(p, ["/", "~"]) ->
        assign(socket, preview: nil, error: "A full path, like ~/projects/#{Path.basename(p)}.")

      full == "/" ->
        assign(socket, preview: nil, error: "Pick a folder inside /, not / itself.")

      Path.dirname(full) == socket.assigns.data["dir"] ->
        plan(assign(socket, name: Path.basename(full)))

      true ->
        go(assign(socket, name: Path.basename(full)), Path.dirname(full))
    end
  end

  # open a folder (nil: the start folder) and preview the move into it
  defp go(socket, dir) do
    a = socket.assigns

    case safe(fn -> actions_mod(a).topic_move_browse(a.tid, dir, others: a.data && a.data["others"]) end, @look) do
      {:ok, d} ->
        name = a.name || Path.basename(d["folder"] || "")
        plan(assign(socket, data: d, filter: "", name: name, use: nil, error: nil, retry: nil, sent: false))

      {:error, r} ->
        assign(socket, error: "The folder list did not load: #{why(r)}", retry: {:go, dir})
    end
  end

  defp dest(%{use: use}) when is_binary(use), do: use
  defp dest(%{data: %{"dir" => dir}, name: name}) when is_binary(name) and name != "", do: Path.join(dir, name)
  defp dest(_a), do: nil

  defp plan(socket) do
    a = socket.assigns

    case dest(a) do
      nil ->
        assign(socket, preview: nil)

      to ->
        case safe(fn -> actions_mod(a).topic_move_preview(a.tid, to) end, @look) do
          {:ok, %{"plan" => p, "hash" => h}} -> assign(socket, preview: %{plan: p, hash: h}, error: nil, retry: nil)
          {:error, r} -> assign(socket, preview: nil, error: "The move could not be checked: #{why(r)}", retry: :plan)
          other -> assign(socket, preview: nil, error: "The move could not be checked: #{why(other)}", retry: :plan)
        end
    end
  end

  defp run(%{assigns: %{preview: %{plan: %{"blockers" => []} = p, hash: h}}} = socket, how) do
    a = socket.assigns
    mod = actions_mod(a)

    call =
      if how == :move,
        do: fn -> mod.topic_move(a.tid, p["to"], h) end,
        else: fn -> mod.topic_move_request(a.tid, p["to"], h) end

    later(assign(socket, state: if(how == :move, do: :moving, else: :requesting), error: nil, retry: nil), how, call)
  end

  defp run(socket, _how), do: {:noreply, socket}

  defp undo(socket) do
    a = socket.assigns

    later(assign(socket, state: :undoing, error: nil, retry: nil), :undo, fn ->
      actions_mod(a).topic_move_undo(a.tid)
    end)
  end

  defp retry(%{assigns: %{retry: {:go, dir}}} = socket), do: {:noreply, go(socket, dir)}
  defp retry(%{assigns: %{retry: :plan}} = socket), do: {:noreply, plan(socket)}
  defp retry(%{assigns: %{retry: :undo}} = socket), do: undo(socket)

  defp retry(%{assigns: %{retry: how}} = socket) when how in [:move, :request] do
    socket = plan(assign(socket, state: nil))
    if socket.assigns.error, do: {:noreply, socket}, else: run(socket, how)
  end

  defp retry(socket), do: {:noreply, socket}

  # a move past the cap runs on: look where the folder is now
  defp check(%{assigns: %{waiting: {how, to}}} = socket) do
    a = socket.assigns

    case safe(fn -> actions_mod(a).topic_move_browse(a.tid, nil, []) end, @look) do
      {:ok, %{"folder" => ^to}} when how == :move -> assign(socket, state: :moved, moved: to, error: nil)
      {:ok, %{"folder" => ^to}} -> assign(socket, state: :undone, error: nil)
      {:ok, _} -> assign(socket, error: "The folder is not there yet. Check again in a moment.")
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

  defp done(socket, :move, {:ok, _}) do
    {:noreply, assign(socket, state: :moved, moved: socket.assigns.preview.plan["to"], error: nil, retry: nil)}
  end

  defp done(socket, :undo, {:ok, _}), do: {:noreply, assign(socket, state: :undone, error: nil, retry: nil)}

  defp done(socket, :request, {:ok, r}) do
    who = if get(r, :route) == "manager", do: "your manager", else: "Lili"
    note = "Access card sent to #{who}. The folder moves after approval; if it is declined, nothing moves."
    {:noreply, assign(socket, state: nil, sent: true, note: note, error: nil)}
  end

  defp done(socket, how, {:error, :still_running}) when how in [:move, :undo] do
    p = socket.assigns.preview.plan

    {:noreply,
     assign(socket, state: :still, waiting: {how, if(how == :move, do: p["to"], else: p["from"])}, error: nil)}
  end

  defp done(socket, how, {:error, :plan_changed}),
    do:
      {:noreply,
       assign(plan(assign(socket, state: nil)), error: "The folder changed since the check: look again.", retry: how)}

  defp done(socket, _how, {:error, {:blocked, b}}),
    do: {:noreply, assign(plan(assign(socket, state: nil)), error: Enum.map_join(b, " ", &Text.blocker/1))}

  defp done(socket, how, res) do
    st = if how == :undo, do: :moved, else: nil
    {:noreply, assign(socket, state: st, error: "#{failed(how)}: #{why(res)}", retry: how)}
  end

  defp failed(:move), do: "The folder did not move"
  defp failed(:undo), do: "The folder did not move back"
  defp failed(:request), do: "The access card was not sent"

  defp why({:error, r}), do: why(r)
  defp why({:error, _code, %{"detail" => d}}), do: why(d)
  defp why({:exit, _}), do: "the move stopped unexpectedly; nothing was half done, try again."
  defp why({:rename_failed, r}), do: "the folder could not be renamed (#{inspect(r)})."
  defp why(:nothing_to_undo), do: "there is no folder move to undo."
  defp why(r) when is_binary(r), do: r
  defp why(r), do: err_text(r)

  @impl true
  def render(assigns) do
    assigns = assign(assigns, to: dest(assigns), d: assigns.data || %{})

    ~H"""
    <div class={["mvb", @state && "mvb-#{@state}"]} id={@id}>
      <.result :if={@state in [:moved, :undoing, :undone, :still]} {assigns} used={used?(@preview)} />
      <div :if={@state not in [:moved, :undoing, :undone, :still]} class="mvb-body">
        <.paths d={@d} to={@to} id={@id} myself={@myself} busy={@state in [:moving, :requesting]} />
        <.browser d={@d} filter={@filter} making={@making} myself={@myself} id={@id} use={@use} />
        <.say {assigns} />
      </div>
    </div>
    """
  end

  defp paths(assigns) do
    ~H"""
    <div class="mvb-paths">
      <div class="mvb-from"><span class="small muted">Now</span><code title={@d["folder"]}>{Text.short(@d["folder"])}</code></div>
      <form class="mvb-to" phx-change="path" phx-submit="path" phx-target={@myself}>
        <label for={"#{@id}-path"} class="small muted">Move to</label>
        <input id={"#{@id}-path"} name="path" value={Text.short(@to)} autocomplete="off" spellcheck="false"
          autocapitalize="off" phx-debounce="400" disabled={@busy} placeholder="~/projects/new-place"/>
      </form>
      <div class="mvb-chips">
        <button :for={s <- @d["shortcuts"] || []} type="button" class={["mvb-chip", s["path"] == @d["dir"] && "on"]}
          phx-click="cd" phx-value-path={s["path"]} phx-target={@myself} title={s["path"]} disabled={@busy}>{s["label"]}</button>
      </div>
    </div>
    """
  end

  defp browser(assigns) do
    assigns = assign(assigns, shown: shown(assigns.d["folders"] || [], assigns.filter))

    ~H"""
    <div class="mvb-browse">
      <div class="mvb-tools">
        <button type="button" class="btn sm ghost" id={"#{@id}-up"} phx-click="up" phx-target={@myself}
          disabled={is_nil(@d["parent"])} aria-label="Up one folder">↑</button>
        <nav class="mvb-crumbs" aria-label="Folder">
          <%= for {c, i} <- Enum.with_index(@d["crumbs"] || []) do %><span :if={i > 0} class="muted">/</span><button type="button" class="mvb-crumb" phx-click="cd" phx-value-path={c["path"]} phx-target={@myself}>{c["name"]}</button><% end %>
        </nav>
        <button :if={@d["exists"] != false and @d["dir"] != @d["folder"]} type="button" class={["btn sm mvb-use", @use == @d["dir"] && "on"]}
          id={"#{@id}-use"} phx-click="use" phx-target={@myself} title={"Use #{@d["dir"]} itself as the topic's folder"}>Use this folder</button>
      </div>
      <form :if={length(@d["folders"] || []) > 8} phx-change="filter" phx-submit="filter" phx-target={@myself} class="mvb-filter">
        <input name="filter" value={@filter} autocomplete="off" placeholder="Filter folders" aria-label="Filter folders" phx-debounce="100"/>
      </form>
      <ul class="mvb-list">
        <li :for={f <- @shown}>
          <button type="button" class={["mvb-dir", f["tag"]]} disabled={f["tag"] == "own"}
            phx-click="cd" phx-value-path={f["path"]} phx-target={@myself}>📁 {f["name"]}<span :if={tag(f["tag"])} class="hint">{tag(f["tag"])}</span></button>
        </li>
        <li :if={(@d["folders"] || []) == []} class="small muted mvb-empty">{if @d["exists"] == false, do: "New folder: it is made when the move runs.", else: "No folders inside."}</li>
        <li :if={(@d["folders"] || []) != [] and @shown == []} class="small muted mvb-empty">No folder here matches.</li>
        <li>
          <button :if={not @making} type="button" class="mvb-new" id={"#{@id}-mkdir"} phx-click="mkdir" phx-target={@myself}>+ New folder here</button>
          <form :if={@making} class="rename-f mvb-newf" phx-submit="mkdir_save" phx-target={@myself}>
            <input name="folder" autocomplete="off" placeholder="New folder name" aria-label="New folder name" autofocus/>
            <button class="btn sm">Add</button><button type="button" class="btn sm ghost" phx-click="mkdir_cancel" phx-target={@myself}>Cancel</button>
          </form>
        </li>
      </ul>
    </div>
    """
  end

  defp tag("own"), do: "this topic"
  defp tag("other"), do: "another topic's folder"
  defp tag("holds"), do: "has topic folders inside"
  defp tag(_), do: nil

  defp shown(folders, f) do
    f = String.downcase(String.trim(f))
    if f == "", do: folders, else: Enum.filter(folders, &String.contains?(String.downcase(&1["name"]), f))
  end

  defp say(assigns) do
    assigns = assign(assigns, plan: (assigns.preview && assigns.preview.plan) || %{})
    assigns = assign(assigns, blockers: assigns.plan["blockers"] || [], need: assigns.plan["needs_access"])

    ~H"""
    <div class="mvb-plan">
      <p :if={@preview && @blockers == []} class="mvb-say" role="status">{Text.say(@plan)}</p>
      <p :if={@blockers == ["same_folder"]} class="small muted">Pick a folder below or type a path.</p>
      <div :for={b <- @blockers -- ["same_folder"]} class="warn mvb-block">{Text.blocker(b, @plan)}</div>
      <div :if={@need && @blockers == []} class="mvb-need">{Text.needs_access(@need)}</div>
      <div :if={@error} class="warn mvb-err" role="alert">{@error}</div>
      <div :if={@note} class="small muted" role="status">{@note}</div>
      <p :if={@state == :moving} class="mvb-busy" role="status"><span class="mvb-spin" aria-hidden="true"></span>Moving the folder…</p>
      <p :if={@state == :requesting} class="mvb-busy" role="status"><span class="mvb-spin" aria-hidden="true"></span>Sending the access card…</p>
      <div class="cdlg-acts">
        <button type="button" class="btn ghost" phx-click="cancel" phx-target={@target} disabled={@state in [:moving, :requesting]}>Cancel</button>
        <button :if={@retry} type="button" class="btn ghost" id={"#{@id}-retry"} phx-click="retry" phx-target={@myself}>Retry</button>
        <button :if={is_nil(@need)} type="button" class="btn primary" id={"#{@id}-go"} phx-click="confirm" phx-target={@myself}
          disabled={is_nil(@preview) or @blockers != [] or @state == :moving}>{go_label(@state, @plan)}</button>
        <button :if={@need} type="button" class="btn primary" id={"#{@id}-req"} phx-click="request" phx-target={@myself}
          disabled={is_nil(@preview) or @blockers != [] or @sent or @state == :requesting}>Request access &amp; move</button>
      </div>
    </div>
    """
  end

  defp used?(%{plan: %{"op" => "use_folder"}}), do: true
  defp used?(_p), do: false

  defp go_label(:moving, _p), do: "Moving…"
  defp go_label(_s, %{"op" => "use_folder"}), do: "Use this folder"
  defp go_label(_s, _p), do: "Move folder"

  defp result(assigns) do
    ~H"""
    <div class="mvb-after" role="status">
      <p :if={@state in [:moved, :undoing] and not @used} class="mvb-ok">✓ Moved. The folder is now at <code>{Text.short(@moved)}</code>.</p>
      <p :if={@state in [:moved, :undoing] and @used} class="mvb-ok">✓ This topic now uses <code>{Text.short(@moved)}</code>. Nothing moved on disk.</p>
      <p :if={@state == :undone} class="mvb-ok">↶ Back. The topic's folder is <code>{Text.short(@preview && @preview.plan["from"])}</code> again.</p>
      <p :if={@state == :still} class="mvb-busy">Still moving after a few minutes; it runs on. Check again to see where the folder is.</p>
      <p :if={@state == :undoing} class="mvb-busy"><span class="mvb-spin" aria-hidden="true"></span>Moving it back…</p>
      <div :if={@error} class="warn mvb-err" role="alert">{@error}</div>
      <div class="cdlg-acts">
        <button :if={@state in [:moved, :undoing]} type="button" class="btn" id={"#{@id}-undo"} phx-click="undo"
          phx-target={@myself} disabled={@state == :undoing}>↶ Undo</button>
        <button :if={@state == :still} type="button" class="btn ghost" id={"#{@id}-check"} phx-click="check" phx-target={@myself}>Check again</button>
        <button type="button" class="btn primary" phx-click="cancel" phx-target={@target} disabled={@state == :undoing}>Close</button>
      </div>
    </div>
    """
  end
end
