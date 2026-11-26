defmodule PoliankaWeb.PagesA.PoliciesLive do
  @moduledoc """
  /t/:tid/policies: the topic's charter policies (ledger `policy` entries), open grants and each session's
  effective access, with Revoke (port of routes.py `/api/topics/{tid}/policies` + `/api/policies/{pid}/revoke`, row 19).
  Editing a session's access stays in the access editor on its session page (`/n/:nid`).
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.PagesA.Common
  alias PoliankaWeb.Read.PagesA, as: R

  @impl true
  def mount(params, session, socket), do: {:ok, Common.mount(params, session, socket, "Policies", :policies)}

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, Common.load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("revoke", %{"policy" => pid}, socket) do
    tid = socket.assigns.tid
    {:noreply, Common.act(socket, "Revoke sent.", fn -> Pages.action(:revoke_policy, [pid, [topic: tid]]) end)}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :d, assigns[:data] || %{policies: [], grants: [], sessions: []})

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div class="topic-page pa-page" id="policies-page">
      <div class="page-head"><h1>Policies &amp; access</h1><div class="sub"><a href={"/t/#{@tid}/overview"}>topic</a> · <a href={"/t/#{@tid}/grants"}>grants</a> · <a href={"/t/#{@tid}/sandbox"}>sandbox</a></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="banner small" id="pa-msg">{@flash_msg}</p>

      <.policy_table d={@d} />
      <.grant_table d={@d} tid={@tid} />
      <.access_table d={@d} />
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  attr :d, :any, default: nil

  defp policy_table(assigns) do
    ~H"""
    <h3>Policies</h3>
    <p :if={@d.policies == []} class="small muted">No policies.</p>
    <div :if={@d.policies != []} class="pa-scroll">
    <table class="tbl pa-tbl" id="policies">
      <tr><th>Effect</th><th>Policy</th><th>Status</th><th>Since</th><th></th></tr>
      <tr :for={p <- @d.policies} id={"pol-#{p["id"]}"}>
        <td><span class="chip">{R.effect(p)}</span></td><td class="pa-wide">{p["text"]}</td><td>{p["status"] || "active"}</td><td>{ago(p["ts"])}</td>
        <td><button class="btn small" phx-click="revoke" phx-value-policy={p["id"]} data-confirm="Revoke this policy?">Revoke</button></td>
      </tr>
    </table>
    </div>
    """
  end

  attr :d, :any, default: nil
  attr :tid, :any, default: nil

  defp grant_table(assigns) do
    ~H"""
    <h3>Open grants</h3>
    <p :if={@d.grants == []} class="small muted">No open grants. <a href={"/t/#{@tid}/grants"}>Grants page</a></p>
    <div :if={@d.grants != []} class="pa-scroll">
    <table class="tbl pa-tbl" id="policy-grants">
      <tr><th>Class</th><th>Allows</th><th>Expires</th><th></th></tr>
      <tr :for={g <- @d.grants} id={"pg-#{g["policy_id"]}"}>
        <td>{g["d12_class"]}</td><td class="pa-wide">{g["allows"] || g["note"]}</td><td>{g["expires_at"] || "-"}</td>
        <td><button class="btn small" phx-click="revoke" phx-value-policy={g["policy_id"]} data-confirm="Revoke this grant?">Revoke</button></td>
      </tr>
    </table>
    </div>
    """
  end

  attr :d, :any, default: nil

  defp access_table(assigns) do
    ~H"""
    <h3>Session access</h3>
    <p :if={@d.sessions == []} class="small muted">No sessions.</p>
    <div :if={@d.sessions != []} class="pa-scroll">
    <table class="tbl pa-tbl" id="session-access">
      <tr><th>Session</th><th>Access</th><th>Sandbox</th></tr>
      <tr :for={s <- @d.sessions} id={"acc-#{s["id"]}"}>
        <td><a href={"/n/#{s["id"]}"}>{s["name"] || s["id"]}</a><span :if={s["root?"]} class="muted"> (manager, fixed)</span></td>
        <td class="pa-wide">{s["access_text"]}</td><td>{s["sandbox_state"]}</td>
      </tr>
    </table>
    </div>
    """
  end
end
