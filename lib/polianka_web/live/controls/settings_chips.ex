defmodule PoliankaWeb.Controls.SettingsChips do
  @moduledoc """
  One small info icon in the session header. Its popover lists the three per-session settings Access, Pace and Plan
  (see `Polianka.Settings`, editable), the kind-of-work marks read from the record (made, ran, found, talked) and the
  read-only facts: model, effort, harness, type, role, offline and access-pending notes. Nothing else sits in the
  title row, so it stays one row at phone width.

  Mount:
      <.live_component module={PoliankaWeb.Controls.SettingsChips} id={"settings-" <> nid} node={session_row} />

  One tap on a chip opens its options, one tap on an option changes the setting (`Actions.set_settings/4`). Pace and
  Plan restart nothing. Access toggles one of read | code | jobs | data and keeps the sandbox relaunch behaviour. The
  tap is Lili's own decision, so a widening needs no second confirmation here.
  Assigns: `:node` (session row), optional `:root` (manager: no settings or marks), `:online`, `:access_pending`,
  `:harness`, `:actions`, `:marks_inject` (counts, for tests).
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias Polianka.Settings
  alias PoliankaWeb.Read.Marks

  @names ~w(access pace plan)
  @titles %{"access" => "Access", "pace" => "Pace", "plan" => "Plan"}
  @marks_ttl_ms 10_000

  @impl true
  def mount(socket),
    do: {:ok, assign(socket, open: nil, info: false, error: nil, marks: nil, marks_at: 0, node: nil, root: false)}

  @impl true
  def update(%{ack_clear: c}, socket), do: {:ok, PoliankaWeb.Ack.clear(socket, c)}

  def update(assigns, socket) do
    socket = assign(socket, assigns)
    row = Map.new(socket.assigns.node || %{}, fn {k, v} -> {to_string(k), v} end)
    socket = assign(socket, set: Settings.of_row(row))
    {:ok, if(socket.assigns.root, do: socket, else: refresh_marks(socket, row["id"]))}
  end

  # the marks cost a few queries: read them at most every few seconds (tests inject `:marks`)
  defp refresh_marks(socket, nid) do
    now = System.monotonic_time(:millisecond)
    a = socket.assigns

    cond do
      is_map(a[:marks_inject]) -> assign(socket, marks: a.marks_inject)
      a.marks && now - a.marks_at < @marks_ttl_ms -> socket
      true -> assign(socket, marks: Marks.counts(nid), marks_at: now)
    end
  end

  @impl true
  def handle_event("open", %{"s" => s}, socket) when s in @names,
    do: {:noreply, assign(socket, open: if(socket.assigns.open == s, do: nil, else: s), error: nil)}

  def handle_event("info", _p, socket),
    do: {:noreply, assign(socket, info: !socket.assigns.info, open: nil, error: nil)}

  def handle_event("close", _p, socket), do: {:noreply, assign(socket, open: nil, info: false)}

  def handle_event("pick", %{"s" => name, "v" => v}, socket) when name in @names do
    a = socket.assigns
    nid = get(a.node, :id)
    value = if name == "access", do: toggled(a.set["access"], v), else: v
    mod = actions_mod(a)

    case safe(fn -> mod.set_settings(nid, name, value, confirm_widen: true) end) do
      {:ok, _} ->
        set = Map.put(a.set, name, if(name == "access", do: Settings.access_list(value), else: value))
        socket = assign(socket, set: set, error: nil, open: if(name == "access", do: name, else: nil))
        {:noreply, socket}

      {:error, r} ->
        {:noreply, assign(socket, error: err_text(r))}
    end
  end

  def handle_event(_e, _p, socket), do: {:noreply, socket}

  @doc """
  The Access tags after tapping `tag`: it is switched on or off. Read alone is the floor (no other tag), and any other
  tag replaces it.
  """
  def toggled(tags, tag) do
    tags = Settings.access_list(tags)
    new = if tag in tags, do: List.delete(tags, tag), else: tags ++ [tag]
    new = if tag == "read", do: ["read"], else: List.delete(new, "read")
    if new == [], do: ["read"], else: new
  end

  defp options("access"), do: Settings.access_values()
  defp options("pace"), do: Settings.paces()
  defp options("plan"), do: Settings.plans()

  defp on?("access", set, v), do: v in Settings.access_list(set["access"])
  defp on?(name, set, v), do: set[name] == v

  defp text(set, name), do: Settings.label(name, set[name])

  @impl true
  def render(assigns) do
    assigns = assign(assigns, row: row_of(assigns.node), warn: warn?(assigns))

    ~H"""
    <span id={@id} class="set-chips" phx-click-away="close" phx-target={@myself}>
      <span class="chpop-anchor">
        <button type="button" id={"#{@id}-info"} class={"chip info-btn#{if @info, do: " on"}#{if @warn, do: " warn"}"} aria-haspopup="true"
          aria-expanded={to_string(@info)} aria-label="Session info" title="Settings, marks, model" phx-click="info" phx-target={@myself}>ⓘ</button>
        <div :if={@info} class="chpop set-info" id={"#{@id}-pop"} phx-window-keydown="close" phx-key="Escape" phx-target={@myself}>
          <div :if={!@root} class="chpop-h">Settings</div>
          <div :for={name <- settings_rows(@root)} class="set-row">
            <button type="button" id={"#{@id}-#{name}"} class={"set-chip set-#{name}#{if @open == name, do: " on"}"} aria-expanded={to_string(@open == name)}
              phx-click="open" phx-value-s={name} phx-target={@myself} title={"#{titles()[name]}: #{meaning_all(name, @set)}"}>
              <b>{titles()[name]}</b><span>{text(@set, name)}</span></button>
            <div :if={@open == name} class="set-opts" id={"#{@id}-pop-#{name}"}>
              <button :for={v <- options(name)} type="button" class={"set-opt#{if on?(name, @set, v), do: " on"}"} id={"#{@id}-#{name}-#{v}"}
                phx-click="pick" phx-value-s={name} phx-value-v={v} phx-target={@myself} aria-pressed={to_string(on?(name, @set, v))}>
                <span class="set-tick">{if on?(name, @set, v), do: "✓", else: ""}</span><b>{v}</b><small>{Settings.meaning(name, v)}</small>
              </button>
              <div :if={@error} class="warn">{@error}</div>
            </div>
          </div>
          <div :if={!@root and Marks.present(@marks || %{}) != []} class="set-marks">
            <span :for={{k, n} <- Marks.present(@marks || %{})} class={"chip mark mark-#{k}"} id={"#{@id}-mark-#{k}"} title={"#{Marks.title(k)}: #{n}"}>{Marks.label(k)} {n}</span>
          </div>
          <div class="chpop-h">Session</div>
          <div :for={{k, v} <- facts(@row, assigns)} class="kv" id={"#{@id}-fact-#{k}"}><span>{k}</span><b>{v}</b></div>
        </div>
      </span>
    </span>
    """
  end

  @doc """
  The thin row above a session page's header: the three settings as read-only tags, one row that never wraps and
  truncates with an ellipsis. A tap on a tag opens the info popover of the header (`SettingsChips` with the same `nid`).
  """
  attr :node, :map, required: true
  attr :nid, :string, required: true

  def strip(assigns) do
    assigns = assign(assigns, set: Settings.of_row(row_of(assigns.node)), names: @names, titles: @titles)

    ~H"""
    <div class="set-strip" id={"settings-#{@nid}-strip"}>
      <button :for={name <- @names} type="button" class={"set-tag set-tag-#{name}"} id={"settings-#{@nid}-tag-#{name}"}
        phx-click="info" phx-target={"#settings-#{@nid}"} title={"#{@titles[name]}: #{meaning_all(name, @set)}"}>
        <b>{@titles[name]}</b> {text(@set, name)}</button>
    </div>
    """
  end

  defp settings_rows(true), do: []
  defp settings_rows(_), do: @names

  defp row_of(node), do: Map.new(node || %{}, fn {k, v} -> {to_string(k), v} end)

  defp warn?(a), do: a[:online] == false or a[:access_pending] == true

  # read-only facts of the session, only those that are known
  defp facts(row, a) do
    [
      {"Model", row["model"]},
      {"Effort", row["thinking"]},
      {"Harness", a[:harness]},
      {"Type", row["mode"]},
      {"Role", row["role"]},
      {"Offline", if(a[:online] == false, do: "the workstation is not connected; this is the last copy")},
      {"Access",
       if(a[:access_pending] == true, do: "pending until the sandbox relaunches (tool-call boundary or end of turn)")}
    ]
    |> Enum.filter(fn {_k, v} -> is_binary(v) and v != "" end)
  end

  defp titles, do: @titles

  defp meaning_all("access", set),
    do: set["access"] |> Settings.access_list() |> Enum.map_join("; ", &Settings.meaning("access", &1))

  defp meaning_all(name, set), do: Settings.meaning(name, set[name])
end
