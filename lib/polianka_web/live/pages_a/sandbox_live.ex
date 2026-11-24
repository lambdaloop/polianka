defmodule PoliankaWeb.PagesA.SandboxLive do
  @moduledoc """
  /t/:tid/sandbox: each session's sandbox state with On / Off / Re-probe, plus topic-wide controls
  (port of routes.py sandbox_ctl `/api/nodes/{nid}/sandbox` and `/api/topics/{tid}/sandbox`, row 25).
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.PagesA.Common

  @impl true
  def mount(params, session, socket), do: {:ok, Common.mount(params, session, socket, "Sandbox", :sandbox)}

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, Common.load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("ctl", %{"op" => op} = p, socket) do
    tid = socket.assigns.tid
    nid = p["node"]
    {:noreply, Common.act(socket, "Sandbox #{op} sent.", fn -> Common.actions().sandbox_ctl(tid, nid, op, []) end)}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :rows, List.wrap(assigns[:data]))

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div class="topic-page pa-page" id="sandbox-page">
      <div class="page-head"><h1>Sandbox</h1><div class="sub"><a href={"/t/#{@tid}/overview"}>topic</a> · <a href={"/t/#{@tid}/policies"}>policies</a></div>
        <div class="actions" id="sandbox-topic">
          <button class="btn small" phx-click="ctl" phx-value-op="on">All on</button>
          <button class="btn small" phx-click="ctl" phx-value-op="off" data-confirm="Turn the sandbox off for the whole topic?">All off</button>
          <button class="btn small" phx-click="ctl" phx-value-op="reprobe">Re-probe</button>
        </div>
      </div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="banner small" id="pa-msg">{@flash_msg}</p>
      <p :if={@rows == []} class="muted">No sessions.</p>
      <div :if={@rows != []} class="pa-scroll">
      <table class="tbl pa-tbl" id="sandbox-sessions">
        <tr><th>Session</th><th>State</th><th>Access</th><th></th></tr>
        <tr :for={s <- @rows} id={"sb-#{s["id"]}"}>
          <td><a href={"/n/#{s["id"]}"}>{s["name"] || s["id"]}</a></td>
          <td><span class={"chip #{cls(s["sandbox_state"])}"}>{s["sandbox_state"]}</span></td>
          <td class="pa-wide">{s["access_text"]}</td>
          <td class="pa-btns">
            <button :if={s["sandbox_state"] in ~w(off failed unavailable)} class="btn small" phx-click="ctl" phx-value-op="on" phx-value-node={s["id"]}>On</button>
            <button :if={s["sandbox_state"] not in ~w(off)} class="btn small" phx-click="ctl" phx-value-op="off" phx-value-node={s["id"]} data-confirm="Turn the sandbox off for this session?">Off</button>
            <button class="btn small" phx-click="ctl" phx-value-op="reprobe" phx-value-node={s["id"]}>Re-probe</button>
          </td>
        </tr>
      </table>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  defp cls(s) when s in ~w(on active enforced), do: "st-ok"
  defp cls(s) when s in ~w(failed unavailable degraded), do: "hold"
  defp cls(_), do: ""
end
