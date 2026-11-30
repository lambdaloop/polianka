defmodule PoliankaWeb.Controls.MoveBrowser do
  @moduledoc """
  The Move folder browser of the topic menu: start from a shortcut (home, where the folder is now, the topic's project
  roots, the folders other topics live in), click folders to go in, Up to go back, type to filter, or create a new
  folder here. The changes panel previews the move in plain words; blockers keep Move folder off. A destination
  outside the topic's write access shows Needs access, and the button becomes Request access & move: one access
  card (manager first inside Lili's topic access, else Lili); the move runs after approval.

  Mount (inside `PoliankaWeb.Controls.TopicOps`):
  `<.live_component module={PoliankaWeb.Controls.MoveBrowser} id="mv" tid={tid} actions={nil} parent="tops" target={cid} />`
  `parent` is the TopicOps id (it gets `done_note:` after a move); `target` gets Cancel.
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias PoliankaWeb.Controls.TopicOpsText, as: Text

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
       note: nil,
       sent: false,
       target: nil,
       parent: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    if socket.assigns.data, do: {:ok, socket}, else: {:ok, go(socket, nil)}
  end

  @impl true
  def handle_event("cd", %{"path" => path}, socket), do: {:noreply, go(socket, path)}

  def handle_event("up", _p, %{assigns: %{data: %{"parent" => up}}} = socket) when is_binary(up),
    do: {:noreply, go(socket, up)}

  def handle_event("up", _p, socket), do: {:noreply, socket}
  def handle_event("filter", %{"filter" => f}, socket), do: {:noreply, assign(socket, filter: f)}
  def handle_event("mkdir", _p, socket), do: {:noreply, assign(socket, making: true, error: nil)}
  def handle_event("mkdir_cancel", _p, socket), do: {:noreply, assign(socket, making: false)}

  def handle_event("mkdir_save", %{"folder" => f}, socket) do
    f = String.trim(f)

    if f in ["", ".", ".."] or String.contains?(f, ["/", "\\", <<0>>]),
      do: {:noreply, assign(socket, error: "A folder name, without slashes.")},
      else: {:noreply, go(assign(socket, making: false), Path.join(socket.assigns.data["dir"], f))}
  end

  def handle_event("name", %{"name" => n}, socket), do: {:noreply, plan(assign(socket, name: String.trim(n)))}
  def handle_event("confirm", _p, socket), do: run(socket, :move)
  def handle_event("request", _p, socket), do: run(socket, :request)

  # open a folder (nil: the start folder) and preview the move into it
  defp go(socket, dir) do
    a = socket.assigns

    case safe(fn -> actions_mod(a).topic_move_browse(a.tid, dir, others: a.data && a.data["others"]) end, @slow) do
      {:ok, d} ->
        name = a.name || Path.basename(d["folder"] || "")
        plan(assign(socket, data: d, filter: "", name: name, error: nil, sent: false))

      {:error, r} ->
        assign(socket, error: err_text(r))
    end
  end

  defp dest(%{data: %{"dir" => dir}, name: name}) when is_binary(name) and name != "", do: Path.join(dir, name)
  defp dest(_a), do: nil

  defp plan(socket) do
    a = socket.assigns

    case dest(a) do
      nil ->
        assign(socket, preview: nil)

      to ->
        case safe(fn -> actions_mod(a).topic_move_preview(a.tid, to) end, @slow) do
          {:ok, %{"plan" => p, "hash" => h}} -> assign(socket, preview: %{plan: p, hash: h}, error: nil)
          {:error, r} -> assign(socket, preview: nil, error: err_text(r))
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

    done(socket, how, safe(call, @slow))
  end

  defp run(socket, _how), do: {:noreply, socket}

  defp done(socket, :move, {:ok, _}) do
    to = socket.assigns.preview.plan["to"]

    send_update(PoliankaWeb.Controls.TopicOps,
      id: socket.assigns.parent,
      done_note: "Folder moved to #{Text.short(to)}."
    )

    {:noreply, socket}
  end

  defp done(socket, :request, {:ok, r}) do
    who = if get(r, :route) == "manager", do: "your manager", else: "Lili"
    note = "Access card sent to #{who}. The folder moves after approval; if it is declined, nothing moves."
    {:noreply, assign(socket, sent: true, note: note, error: nil)}
  end

  defp done(socket, _how, {:error, :plan_changed}),
    do: {:noreply, assign(plan(socket), error: "The folder changed since the preview: check the new plan.")}

  defp done(socket, _how, {:error, {:blocked, b}}),
    do: {:noreply, assign(plan(socket), error: Enum.map_join(b, " ", &Text.blocker/1))}

  defp done(socket, _how, {:error, r}), do: {:noreply, assign(socket, error: err_text(r))}

  @tags %{
    "own" => "this topic's folder",
    "other" => "another topic's folder: can't move inside it",
    "holds" => "has topic folders inside",
    "free" => "no topic in it"
  }

  @access %{"granted" => "access granted", "manager" => "needs access (your manager)", "lili" => "needs access"}

  defp shown(folders, f) do
    f = String.downcase(String.trim(f))
    if f == "", do: folders, else: Enum.filter(folders, &String.contains?(String.downcase(&1["name"]), f))
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, to: dest(assigns), d: assigns.data || %{}, tags: @tags, access_label: @access)

    ~H"""
    <div class="mvb" id={@id}>
      <div class="mvb-start">
        <h4 class="smenu-h">Start here</h4>
        <div class="mvb-chips">
          <button :for={s <- @d["shortcuts"] || []} type="button" class={["mvb-chip", s["path"] == @d["dir"] && "on"]}
            phx-click="cd" phx-value-path={s["path"]} phx-target={@myself} title={s["path"]}>
            {s["label"]}<span class={["mvb-acc", s["access"] != "granted" && "need"]}>{@access_label[s["access"]]}</span></button>
        </div>
      </div>
      <.browser d={@d} filter={@filter} making={@making} myself={@myself} id={@id} tags={@tags} />
      <.changes {assigns} />
    </div>
    """
  end

  defp browser(assigns) do
    ~H"""
    <div class="mvb-browse">
      <nav class="mvb-crumbs" aria-label="Folder">
        <%= for {c, i} <- Enum.with_index(@d["crumbs"] || []) do %><span :if={i > 0} class="muted">›</span><button type="button" class="mvb-crumb" phx-click="cd" phx-value-path={c["path"]} phx-target={@myself}>{c["name"]}</button><% end %>
      </nav>
      <div class="row mvb-tools">
        <button type="button" class="btn sm ghost" id={"#{@id}-up"} phx-click="up" phx-target={@myself} disabled={is_nil(@d["parent"])}>↑ Up</button>
        <form phx-change="filter" phx-submit="filter" phx-target={@myself} class="mvb-filter">
          <input name="filter" value={@filter} autocomplete="off" placeholder="Type to filter folders..." aria-label="Filter folders" phx-debounce="100"/>
        </form>
      </div>
      <button :if={not @making} type="button" class="mvb-new" id={"#{@id}-mkdir"} phx-click="mkdir" phx-target={@myself}>+ Create folder here</button>
      <form :if={@making} class="rename-f mvb-newf" phx-submit="mkdir_save" phx-target={@myself}>
        <input name="folder" autocomplete="off" placeholder="New folder name" aria-label="New folder name" autofocus/>
        <button class="btn">Create</button><button type="button" class="btn ghost" phx-click="mkdir_cancel" phx-target={@myself}>Cancel</button>
      </form>
      <p :if={@d["exists"] == false} class="small muted">New folder: it is made when the move runs.</p>
      <ul class="mvb-list">
        <li :for={f <- shown(@d["folders"] || [], @filter)}>
          <button type="button" class={["mvb-dir", f["tag"]]} disabled={f["tag"] in ["other", "own"]}
            phx-click="cd" phx-value-path={f["path"]} phx-target={@myself}>📁 {f["name"]}<span class="hint">{@tags[f["tag"]]}</span></button>
        </li>
        <li :if={(@d["folders"] || []) != [] and shown(@d["folders"], @filter) == []} class="small muted">No folder here matches.</li>
      </ul>
    </div>
    """
  end

  defp changes(assigns) do
    assigns = assign(assigns, plan: (assigns.preview && assigns.preview.plan) || %{})
    assigns = assign(assigns, blockers: assigns.plan["blockers"] || [], need: assigns.plan["needs_access"])

    ~H"""
    <div class="mvb-plan">
      <form phx-change="name" phx-submit="name" phx-target={@myself} class="mvb-name">
        <label for={"#{@id}-name"} class="small muted">Name in the new place</label>
        <input id={"#{@id}-name"} name="name" value={@name} autocomplete="off" phx-debounce="300"/>
      </form>
      <div class="small mvb-dest">Destination: <code>{Text.short(@to)}</code></div>
      <h4 class="smenu-h">What this move changes</h4>
      <ul :if={@preview} class="tops-lines small"><li :for={l <- Text.lines(@plan)}>{l}</li></ul>
      <div :for={b <- @blockers} class="warn">{Text.blocker(b, @plan)}</div>
      <div :if={@need && @blockers == []} class="mvb-need">{Text.needs_access(@need)}</div>
      <div :if={@error} class="warn">{@error}</div>
      <div :if={@note} class="small muted" role="status">{@note}</div>
      <div class="cdlg-acts">
        <button type="button" class="btn ghost" phx-click="cancel" phx-target={@target}>Cancel</button>
        <button :if={is_nil(@need)} type="button" class="btn" id={"#{@id}-go"} phx-click="confirm" phx-target={@myself}
          disabled={is_nil(@preview) or @blockers != []}>Move folder</button>
        <button :if={@need} type="button" class="btn" id={"#{@id}-req"} phx-click="request" phx-target={@myself}
          disabled={is_nil(@preview) or @blockers != [] or @sent}>Request access &amp; move</button>
      </div>
    </div>
    """
  end
end
