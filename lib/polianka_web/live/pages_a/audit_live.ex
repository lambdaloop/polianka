defmodule PoliankaWeb.PagesA.AuditLive do
  @moduledoc "/t/:tid/audit: activity log of automated decisions with Undo (port of audit.html, row 20)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  alias PoliankaWeb.PagesA.Common
  alias PoliankaWeb.Read.PagesA, as: R

  @impl true
  def mount(params, session, socket), do: {:ok, Common.mount(params, session, socket, "Activity log", :audit)}

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, Common.load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("undo", %{"row" => row}, socket) do
    tid = socket.assigns.tid

    {:noreply,
     Common.act(socket, "Undo sent.", fn -> Common.actions().audit_undo(tid, row, idem_key: "audit-undo-#{row}") end)}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :rows, List.wrap(assigns[:data]))

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div class="topic-page pa-page" id="audit-page">
      <div class="page-head"><h1>Activity log</h1><div class="sub"><a href={"/t/#{@tid}/overview"}>topic</a> · everything not decided by you, newest first</div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={@flash_msg} class="banner small" id="pa-msg">{@flash_msg}</p>
      <p :if={@rows == []} class="muted">No automated decisions yet.</p>
      <div :for={r <- @rows} class="card pa-row" id={"audit-#{r["event_rowid"]}"}>
        <div class="small muted pa-line">{ago(r["ts"])} · {r["node_name"] || r["node"] || ""} · <span class="chip">{r["kind"]}</span> {r["actor"]}</div>
        <div class="pa-take">{r["takeaway"]}</div>
        <div :if={why(r["why"])} class="small muted pa-line">{why(r["why"])}</div>
        <button :if={is_map(r["undo"]) and !r["undone_by"]} class="btn" phx-click="undo" phx-value-row={r["event_rowid"]}
          data-confirm="Undo this?">{R.undo_label(r["undo"])}</button>
        <span :if={r["undone_by"]} class="chip st-ok">undone{undone_suffix(r["undo"])}</span>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  defp why(nil), do: nil
  defp why(s) when is_binary(s), do: Polianka.ContextRef.strip(s)

  defp why(%{} = m0) do
    m = Polianka.ContextRef.strip_deep(m0)
    m["text"] || m["summary"] || m["reason"] || Enum.map_join(m, "; ", fn {k, v} -> "#{k}: #{inspect(v)}" end)
  end

  defp why(l) when is_list(l), do: Enum.map_join(l, "; ", &(why(&1) || ""))
  defp why(v), do: to_string(v)

  defp undone_suffix(%{"op" => "revert_commit", "args" => a}), do: " (reverted #{R.short(a["sha"])})"
  defp undone_suffix(_), do: ""
end
