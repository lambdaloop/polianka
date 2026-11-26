defmodule PoliankaWeb.GrantsLive do
  @moduledoc "/t/:tid/grants: open and past grants with revoke (hub grants page, row 18)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)
    socket = socket |> assign(tid: tid, load_error: nil, flash_msg: nil, page_title: "Grants") |> load()
    {:ok, socket}
  end

  defp load(socket),
    do: Pages.assign_read(socket, :grants, :table, [socket.assigns.tid, "grants"], Map.get(socket.assigns, :grants, []))

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("revoke", %{"policy" => pid}, socket) do
    msg =
      case Pages.action(:revoke_policy, [pid, [topic: socket.assigns.tid]]) do
        {:error, e} -> "Revoke failed: " <> Pages.format_err(e)
        _ -> "Grant revoked."
      end

    {:noreply, socket |> assign(flash_msg: msg) |> load()}
  end

  @doc "Split rows into {open, past}, newest first."
  def split(rows) do
    rows = Enum.sort_by(List.wrap(rows), &to_string(g(&1, :created_at)), :desc)
    Enum.split_with(rows, &(to_string(g(&1, :state)) == "open"))
  end

  @doc "Short scope text."
  def scope(r) do
    case g(r, :scope) do
      %{} = m when map_size(m) > 0 ->
        m |> Enum.map(fn {k, v} -> "#{k}: #{v |> List.wrap() |> Enum.join(", ")}" end) |> Enum.join("; ")

      s when is_binary(s) ->
        s

      _ ->
        "any"
    end
  end

  @impl true
  def render(assigns) do
    {open, past} = split(if is_list(assigns.grants), do: assigns.grants, else: [])
    assigns = assign(assigns, open: open, past: past)

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div class="topic-page" id="grants-page">
      <div class="page-head"><h1>Grants</h1><div class="sub"><a href={"/t/#{@tid}/overview"}>topic</a> · {length(@open)} open</div></div>
      <p :if={assigns[:load_error]} class="banner small" id="load-error">{assigns[:load_error]}</p>
      <p :if={@flash_msg} class="banner small" id="grants-msg">{@flash_msg}</p>
      <h3>Open</h3>
      <p :if={@open == []} class="muted">No open grants.</p>
      <table :if={@open != []} class="tbl" id="grants-open">
        <tr><th>Class</th><th>Scope</th><th>By</th><th>Created</th><th>Last used</th><th>Expires</th><th></th></tr>
        <tr :for={r <- @open} id={"grant-#{g(r, :policy_id)}"}>
          <td>{g(r, :d12_class)}</td><td>{scope(r)}</td><td>{g(r, :created_by)}</td>
          <td>{ago(g(r, :created_at))}</td><td>{if g(r, :last_used_at), do: ago(g(r, :last_used_at)), else: "never"}</td>
          <td>{g(r, :expires_at) || "-"}</td>
          <td><button phx-click="revoke" phx-value-policy={g(r, :policy_id)} data-confirm="Revoke this grant?">Revoke</button></td>
        </tr>
      </table>
      <h3>Past</h3>
      <p :if={@past == []} class="muted">None.</p>
      <table :if={@past != []} class="tbl" id="grants-past">
        <tr><th>Class</th><th>Scope</th><th>State</th><th>Created</th><th>Ended</th></tr>
        <tr :for={r <- @past}><td>{g(r, :d12_class)}</td><td>{scope(r)}</td><td>{g(r, :state)}</td><td>{ago(g(r, :created_at))}</td><td>{ago(g(r, :revoked_at))}</td></tr>
      </table>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
