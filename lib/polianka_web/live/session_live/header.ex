defmodule PoliankaWeb.SessionLive.Header do
  @moduledoc """
  Session header (title row, tabs, chips, context usage) function components.
  """
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]
  import PoliankaWeb.SessionLive.Components, only: [archived_chips: 1]

  attr :s, :map, required: true
  attr :nid, :string, required: true
  attr :tid, :any
  attr :tname, :any
  attr :root, :boolean, default: false
  attr :online, :boolean, default: true
  attr :jobs, :integer, default: 0
  attr :jb, :any, default: nil
  attr :has_report, :boolean, default: false
  attr :jobs_dlg, :any, default: nil, doc: "the open job list (%{jobs, now}) or nil"
  attr :dec, :list, default: [], doc: "open asks for the top-bar Decisions control"
  attr :names, :map, default: %{}
  attr :tabs, :any, default: nil
  attr :parent_name, :any, default: nil, doc: "the name of the session this one reports to"

  def shead(assigns) do
    assigns = shead_assigns(assigns)

    ~H"""
    <PoliankaWeb.Components.PageHead.head row_id={"status-#{@nid}"} tabs_id={"sess-tabs-#{@nid}"} status={@status} status_label={@slabel} title={@title} pic_tid={@tid}
      topic={!@root && @tid && %{name: @tname || "Topic", href: "/t/#{@tid}"}} tabs={@tabs || sess_tabs(@root, @tid, @nid, true, :chat)}>
      <:main>
          <.live_component :if={@mode || @s["role"] || @root} module={PoliankaWeb.Controls.SettingsChips} id={"settings-#{@nid}"} node={Map.put(@s, "id", @nid)} root={@root}
            online={@online} access_pending={@access_pending} harness={@harness} facts={@facts} />
          <.archived_chips s={@s} root={@root} topic={assigns[:topic_row]} />
          <span :if={!@root && renamed(@s)} class="small muted srenamed" id={"renamed-#{@nid}"}>renamed {renamed(@s)["from"]} to {renamed(@s)["to"]}</span>
      </:main>
      <:side>
          <PoliankaWeb.Components.Decisions.chip open={@dec} names={@names} nid={@nid} tid={@tid} />
          <PoliankaWeb.Components.Jobs.chip :if={@jb} badge={@jb} nid={@nid} />
          <span id="jobs-host" phx-hook="JobsHost" data-nid={@nid} hidden></span>
          <div :if={@jobs_dlg && @jobs_dlg[:jobs]} id="jobs-live">
            <PoliankaWeb.Components.Jobs.pop jobs={@jobs_dlg.jobs} now={@jobs_dlg.now} on_close="jobs_close" />
          </div>
          <button :if={!@jb and @jobs > 0} type="button" class="chip jobs" data-jobs-pop={@nid} title={"#{@jobs} job(s) running"}>⧗ <span class="jn">{@jobs}</span></button>
          <span :if={@online} class="controls">
            <button type="button" class="btn ghost" phx-click="menu" phx-value-open="1" aria-label="Session menu" title="More">⋯</button>
          </span>
      </:side>
    </PoliankaWeb.Components.PageHead.head>
    """
  end

  defp renamed(s) do
    case g(s, :renamed) do
      %{} = r -> %{"from" => g(r, :from), "to" => g(r, :to)}
      _ -> nil
    end
  end

  @doc false
  # a rollup that lags behind the session's own cost must not lower the chip
  def shown_cost(roll, cost) when is_number(roll) and is_number(cost), do: max(roll, cost)
  def shown_cost(roll, cost), do: roll || cost

  defp status_label("complete"), do: "✔Completed"
  defp status_label("starting"), do: "Starting up"
  defp status_label(disp), do: disp |> String.replace("_", " ") |> String.capitalize()

  defp sigma?(roll, cost) when is_number(roll) and is_number(cost), do: roll > cost + 0.005
  defp sigma?(_, _), do: false

  defp shead_assigns(assigns) do
    s = assigns.s
    status = to_string(g(s, :status) || "idle")
    online = Map.get(assigns, :online, true)
    cost = num(g(s, :cost_usd)) || num(g(s, :cost))
    roll = num(g(s, :rollup_cost))
    shown = shown_cost(roll, cost)
    disp = PoliankaWeb.Sidebar.disp(Map.put(s, "_offline", !online))
    disp = to_string(if disp == status, do: g(s, :display_status) || disp, else: disp)

    assign(assigns,
      status: if(disp == "starting", do: "working", else: disp),
      slabel: status_label(disp),
      cost: shown,
      sigma: sigma?(roll, cost),
      own_cost: cost,
      roll: roll,
      harness: g(s, :harness),
      mode: g(s, :mode),
      online: online,
      access: g(s, :access),
      access_pending: PoliankaWeb.Sidebar.access_pending?(s),
      title: if(assigns.root, do: assigns.tname || g(s, :name), else: g(s, :name) || assigns.nid),
      facts: facts(s, shown, roll, cost, assigns)
    )
  end

  # the Session part of the ⓘ popover: cost (own and with sub-sessions), context, started, reports to
  defp facts(s, shown, roll, cost, assigns) do
    [
      {"Cost", cost_text(shown, roll, cost)},
      {"Context", ctx_text(g(s, :context_tokens), g(s, :context_window))},
      {"Started", PoliankaWeb.ReportLive.Model.Revs.et(g(s, :created_at))},
      {"Reports to", reports_to(g(s, :parent), assigns)}
    ]
  end

  defp cost_text(shown, roll, cost) do
    own = PoliankaWeb.Sidebar.money(cost, "$0")
    if sigma?(roll, cost), do: "#{own} · with sub-sessions #{PoliankaWeb.Sidebar.money(shown, "$0")}", else: own
  end

  defp ctx_text(used, win) when is_number(used) and is_number(win) and win > 0, do: "#{kfmt(used)} / #{kfmt(win)}"
  defp ctx_text(_, _), do: nil

  @doc "The name of the session `s` reports to, from the sidebar model (no reads): its topic's manager or a session."
  def parent_name(side, s) do
    p = g(s || %{}, :parent)

    Enum.find_value(side || [], fn t ->
      cond do
        p in [nil, ""] -> nil
        t[:manager] == p -> "#{t[:name]} manager"
        true -> Enum.find_value(PoliankaWeb.Sidebar.Model.flatten(t[:kids] || []), &(&1[:id] == p && &1[:name]))
      end
    end)
  end

  defp reports_to(nil, _), do: nil
  defp reports_to("", _), do: nil
  defp reports_to(parent, a), do: a.names[parent] || a[:parent_name] || to_string(parent)

  @doc "The tabs of a session (or, for the manager, its topic): Chat, Overview | Research, Development."
  def sess_tabs(root, tid, nid, _show, on, extra \\ %{}) do
    [%{id: "sess-tab-chat", label: "Chat", href: "/n/#{nid}", on: on == :chat}] ++
      if(root && tid,
        do: [
          Map.merge(
            %{id: "sess-tab-ov", label: "Overview", href: "/t/#{tid}/overview", on: on == :overview},
            extra[:overview] || %{}
          )
        ],
        else: []
      ) ++
      if(root && tid,
        do: [],
        else: [
          Map.merge(
            %{id: "sess-tab-report", label: "Research", href: "/n/#{nid}/report", on: on == :research},
            extra[:research] || %{}
          ),
          Map.merge(
            %{id: "sess-tab-dev", label: "Development", href: "/n/#{nid}/report?tab=dev", on: on == :dev},
            extra[:dev] || %{}
          )
        ]
      )
  end

  defp num(n) when is_number(n), do: n * 1.0
  defp num(_), do: nil

  attr :s, :map, required: true
  attr :nid, :string, required: true

  def ctx_usage(assigns) do
    used = g(assigns.s, :context_tokens)
    win = g(assigns.s, :context_window)

    if is_number(used) and is_number(win) and win > 0 do
      pct = round(used * 100 / win)

      level =
        cond do
          pct >= 95 -> " high"
          pct >= 80 -> " warn"
          true -> ""
        end

      assigns = assign(assigns, used: used, win: win, pct: pct, level: level)

      ~H"""
      <span class={"ctxu#{@level}"} id={"ctxu-#{@nid}"} title={"Context: #{grp(@used)} of #{grp(@win)} tokens (#{@pct}%)"}>
        <span class="ctxu-t">{kfmt(@used)} / {kfmt(@win)}</span><span class="ctxu-b"><i style={"width:#{min(@pct, 100)}%"}></i></span><span class="ctxu-p hide-phone">{@pct}%</span>
      </span>
      """
    else
      ~H""
    end
  end

  defp kfmt(n) when n >= 1_000_000, do: trim0(n / 1_000_000) <> "M"
  defp kfmt(n) when n >= 1000, do: "#{round(n / 1000)}k"
  defp kfmt(n), do: "#{n}"

  defp trim0(f), do: f |> Float.round(1) |> :erlang.float_to_binary(decimals: 1) |> String.replace_suffix(".0", "")

  defp grp(n),
    do:
      n
      |> round()
      |> Integer.to_string()
      |> String.reverse()
      |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
      |> String.reverse()
end
