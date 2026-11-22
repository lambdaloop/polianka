defmodule PoliankaWeb.PairLive do
  @moduledoc "/pair?code=XXXX-XXXX : approve or deny a workstation pairing (port of hub pair.html)."
  use Phoenix.LiveView
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(params, session, socket), do: {:ok, socket |> assign(code: PoliankaWeb.ExtHttp.HostStore.norm_code(Pages.param(params, session, "code") || ""), flash_msg: nil, page_title: "Pair") |> load()}

  defp load(s) do
    s = Pages.assign_read(s, :pending, :pairings_pending, [], [])
    if s.assigns.code == "", do: assign(s, :req, nil), else: Pages.assign_read(s, :req, :pairing, [s.assigns.code], nil)
  end

  @impl true
  def handle_event("decide", %{"approve" => a}, s) do
    msg =
      case Pages.action(:decide_pair, [s.assigns.code, a == "1"]) do
        {:ok, _} -> if a == "1", do: "Approved. The workstation will connect in a few seconds.", else: "Denied."
        {:error, m} -> Pages.format_err(m)
      end

    {:noreply, s |> assign(:flash_msg, msg) |> load()}
  end

  def handle_event("lookup", %{"code" => c}, s), do: {:noreply, s |> assign(code: PoliankaWeb.ExtHttp.HostStore.norm_code(c), flash_msg: nil) |> load()}

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={assigns[:side]} cur_topic={assigns[:cur_topic]}>
    <div id="pair">
      <div class="page-head"><div><h1>Pair a workstation</h1><div class="sub">Check the code matches the one on the workstation.</div></div></div>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <form phx-submit="lookup" id="code-form"><input name="code" value={@code} placeholder="XXXX-XXXX"/><button class="btn">Look up</button></form>
      <div :if={@req} class="card" id="pair-req">
        <div><strong>{@req["code"]}</strong> · {@req["hostname"] || "?"} <span class="chip">{@req["state"]}</span></div>
        <div class="small muted">alias {@req["host_alias"]} · {@req["client_ip"]}<span :if={@req["alias_has_token"]}> · approving replaces the existing token of this name</span></div>
        <div :if={@req["state"] == "pending"}>
          <button class="btn" phx-click="decide" phx-value-approve="1" id="approve">Approve</button>
          <button class="btn" phx-click="decide" phx-value-approve="0" id="deny">Deny</button>
        </div>
      </div>
      <p :if={@code != "" and is_nil(@req)} class="muted" id="unknown">No pairing request with that code (it may have expired).</p>
      <div :if={@pending != []} class="small">Pending: <a :for={p <- @pending} class="chip" href={"/pair?code=#{p["code"]}"}>{p["code"]}</a></div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
