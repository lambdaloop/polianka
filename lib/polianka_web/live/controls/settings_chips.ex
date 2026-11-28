defmodule PoliankaWeb.Controls.SettingsChips do
  @moduledoc """
  The three per-session settings in the session header: Access, Pace and Plan, one chip each (see `Polianka.Settings`),
  and the kind-of-work marks read from the record (made, ran, found, talked).

  Mount:
      <.live_component module={PoliankaWeb.Controls.SettingsChips} id={"settings-" <> nid} node={session_row} />

  One tap on a chip opens its options, one tap on an option changes the setting (`Actions.set_settings/4`). Pace and
  Plan restart nothing. Access toggles one of read | code | jobs | data and keeps the sandbox relaunch behaviour. The
  tap is Lili's own decision, so a widening needs no second confirmation here.
  Assigns: `:node` (session row), optional `:actions`, `:marks_inject` (counts, for tests).
  """
  use Phoenix.LiveComponent
  import PoliankaWeb.Controls.Helpers
  alias Polianka.Settings
  alias PoliankaWeb.Read.Marks

  @names ~w(access pace plan)
  @titles %{"access" => "Access", "pace" => "Pace", "plan" => "Plan"}
  @marks_ttl_ms 10_000

  @impl true
  def mount(socket), do: {:ok, assign(socket, open: nil, error: nil, marks: nil, marks_at: 0, node: nil)}

  @impl true
  def update(%{ack_clear: c}, socket), do: {:ok, PoliankaWeb.Ack.clear(socket, c)}

  def update(assigns, socket) do
    socket = assign(socket, assigns)
    row = Map.new(socket.assigns.node || %{}, fn {k, v} -> {to_string(k), v} end)
    {:ok, socket |> assign(set: Settings.of_row(row)) |> refresh_marks(row["id"])}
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

  def handle_event("close", _p, socket), do: {:noreply, assign(socket, open: nil)}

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
    ~H"""
    <span id={@id} class="set-chips" phx-click-away="close" phx-target={@myself}>
      <span :for={name <- ~w(access pace plan)} class="chpop-anchor">
        <button type="button" id={"#{@id}-#{name}"} class={"chip set-chip set-#{name}#{if @open == name, do: " on"}"} aria-haspopup="true"
          aria-expanded={to_string(@open == name)} phx-click="open" phx-value-s={name} phx-target={@myself}
          title={"#{titles()[name]}: #{meaning_all(name, @set)}"}><b>{titles()[name]}</b> {text(@set, name)}</button>
        <div :if={@open == name} class="chpop set-pop" id={"#{@id}-pop-#{name}"} phx-window-keydown="close" phx-key="Escape" phx-target={@myself}>
          <div class="chpop-h">{titles()[name]}{if name == "access", do: " (any mix)"}</div>
          <button :for={v <- options(name)} type="button" class={"set-opt#{if on?(name, @set, v), do: " on"}"} id={"#{@id}-#{name}-#{v}"}
            phx-click="pick" phx-value-s={name} phx-value-v={v} phx-target={@myself} aria-pressed={to_string(on?(name, @set, v))}>
            <span class="set-tick">{if on?(name, @set, v), do: "✓", else: ""}</span><b>{v}</b><small>{Settings.meaning(name, v)}</small>
          </button>
          <div :if={@error} class="warn">{@error}</div>
        </div>
      </span>
      <span :for={{k, n} <- Marks.present(@marks || %{})} class={"chip mark mark-#{k}"} id={"#{@id}-mark-#{k}"} title={"#{Marks.title(k)}: #{n}"}>{Marks.label(k)} {n}</span>
    </span>
    """
  end

  defp titles, do: @titles

  defp meaning_all("access", set),
    do: set["access"] |> Settings.access_list() |> Enum.map_join("; ", &Settings.meaning("access", &1))

  defp meaning_all(name, set), do: Settings.meaning(name, set[name])
end
