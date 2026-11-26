defmodule PoliankaWeb.RecoveryLive do
  @moduledoc "/t/:tid/recovery : latest recovery briefing with per-row resume/kill and fix Apply now (TS recovery cards)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic, :tid]}
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)
    {:ok, socket |> assign(tid: tid, load_error: nil, flash_msg: nil, page_title: "Recovery") |> load()}
  end

  defp load(socket) do
    case Pages.action(:recovery_latest, [socket.assigns.tid, []]) do
      {:ok, b} -> assign(socket, briefing: b, load_error: nil)
      {:error, why} -> assign(socket, briefing: nil, load_error: Pages.format_err(why))
    end
  end

  @impl true
  def handle_event("row", %{"nid" => nid, "act" => act}, socket) do
    msg =
      case Pages.action(:recovery_row, [nid, act, [topic: socket.assigns.tid, idem_key: Pages.idem_key()]]) do
        {:ok, _} -> "Done: #{act} #{nid}."
        {:error, why} -> "Failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  def handle_event("apply", %{"ref" => ref}, socket) do
    msg =
      case Pages.action(:recovery_apply, [socket.assigns.tid, "fix", ref, [idem_key: Pages.idem_key()]]) do
        {:ok, _} -> "Applied fix #{ref}."
        {:error, why} -> "Apply failed: " <> Pages.format_err(why)
      end

    {:noreply, socket |> assign(:flash_msg, msg) |> load()}
  end

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  defp items(b), do: List.wrap(b["items"])

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div id="recovery">
      <div class="page-head"><div><h1>Recovery</h1>
        <div class="sub">What the hub found after the last restart. Nothing acts without a tap.</div></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <p :if={is_nil(@briefing) and is_nil(@load_error)} class="small" id="no-briefing">No recovery briefing for this topic.</p>
      <div :if={@briefing} id="briefing">
        <p :if={@briefing["takeaway"]} class="small">{@briefing["takeaway"]}</p>
        <div :for={it <- items(@briefing)} class="card fyi" id={"rec-#{it["kind"]}-#{it["id"] || it["ref"]}"}>
          <b>{it["name"] || it["id"] || it["ref"]}</b> <span class="small">{it["kind"]} {it["status_now"] || it["status"]}</span>
          <span :if={it["kind"] == "session"}>
            <button phx-click="row" phx-value-nid={it["id"]} phx-value-act="resume" id={"resume-#{it["id"]}"}>Resume</button>
            <button phx-click="row" phx-value-nid={it["id"]} phx-value-act="resume_idle" id={"idle-#{it["id"]}"}>Resume idle</button>
            <button phx-click="row" phx-value-nid={it["id"]} phx-value-act="kill" id={"kill-#{it["id"]}"}>Kill</button>
          </span>
          <button :if={it["kind"] == "fix"} phx-click="apply" phx-value-ref={it["ref"] || it["id"]} id={"apply-#{it["ref"] || it["id"]}"}>Apply now</button>
        </div>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
