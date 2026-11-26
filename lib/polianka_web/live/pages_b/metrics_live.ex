defmodule PoliankaWeb.PagesB.MetricsLive do
  @moduledoc "/metrics/view?scope=&days= : daily counts and snapshot (parity row 22, TS metrics.html)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.Read.PagesB

  # live_isolated (tests) has no router params: take them from session["params"]
  defp ps(p, s), do: if(is_map(p), do: p, else: s["params"] || %{})

  @impl true
  def mount(params, session, socket) do
    params = ps(params, session)
    scope = params["scope"] || "hub"

    days =
      case Integer.parse(params["days"] || "14") do
        {n, _} when n in 1..90 -> n
        _ -> 14
      end

    {:ok, m} = PagesB.metrics(scope, days)
    {:ok, assign(socket, scope: scope, days: days, scopes: PagesB.scopes(), m: m, page_title: "Metrics")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side}>
    <div id="metrics" class="pb">
      <div class="page-head"><div><h1>Metrics</h1><div class="sub">Daily activity for {@scope}, last {@days} days.</div></div></div>
      <div class="pb-chips"><a :for={s <- @scopes} href={"/metrics/view?scope=#{s}&days=#{@days}"} class={["chip", s == @scope && "ok"]}>{s}</a></div>
      <div class="pb-chips"><a :for={d <- [7, 14, 30, 90]} href={"/metrics/view?scope=#{@scope}&days=#{d}"} class={["chip", d == @days && "ok"]}>{d}d</a></div>
      <table class="tbl" id="snapshot"><tbody><tr :for={{k, v} <- @m.snapshot}><th class="ell">{k}</th><td class="num">{if v == nil, do: "–", else: v}</td></tr></tbody></table>
      <div class="pb-scroll"><table class="tbl" id="daily">
        <thead><tr><th>day</th><th :for={n <- @m.names} class="ell">{n}</th></tr></thead>
        <tbody><tr :for={d <- Enum.reverse(@m.days)}><td class="ell">{d}</td><td :for={n <- @m.names} class="num">{get_in(@m.series, [d, n]) || 0}</td></tr></tbody>
      </table></div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
