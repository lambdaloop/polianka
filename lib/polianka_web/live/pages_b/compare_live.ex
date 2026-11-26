defmodule PoliankaWeb.PagesB.CompareLive do
  @moduledoc "/compare?r=a,b | ?near=rid : results side by side (parity row 21, TS compare.html)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.Read.PagesB

  # live_isolated (tests) has no router params: take them from session["params"]
  defp ps(p, s), do: if(is_map(p), do: p, else: s["params"] || %{})

  @impl true
  def mount(params, session, socket) do
    params = ps(params, session)
    ids = (params["r"] || "") |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    {data, err} =
      case PagesB.compare(ids, params["near"]) do
        {:ok, d} -> {d, nil}
        {:error, :not_found} -> {nil, "No such results."}
        {:error, why} -> {nil, "Compare needs " <> to_string(why) <> " (?r=a,b or ?near=id)."}
      end

    {:ok, assign(socket, data: data, load_error: err, page_title: "Compare")}
  end

  def fmt(nil), do: "–"
  def fmt(v) when is_float(v), do: :erlang.float_to_binary(v, [:compact, decimals: 4])
  def fmt(v) when is_binary(v), do: v
  def fmt(v), do: inspect(v)
  def delta(nil), do: ""
  def delta(d) when d == 0, do: ""
  def delta(d) when d > 0, do: "+" <> fmt(d)
  def delta(d), do: fmt(d)

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side}>
    <div id="compare" class="pb">
      <div class="page-head"><div><h1>Compare</h1><div class="sub">Results side by side; best value per metric is marked, deltas are against the first.</div></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <div :if={@data} class="pb-scroll">
      <table class="tbl pb-cmp" id="cmp">
        <thead><tr><th></th><th :for={r <- @data.results} class="ell"><a href={"/r/#{r["id"]}"}>{r["title"] || r["id"]}</a><div class="small muted ell">{r["status"]} · {r["topic"]}</div></th></tr></thead>
        <tbody>
          <tr :for={m <- @data.metrics} id={"m-#{m.name}"}><th class="ell">{m.name} <span class="small muted">{if m.better == "lower", do: "↓", else: "↑"}</span></th>
            <td :for={c <- m.cells} class={["num", c.best && "best"]}>{fmt(c.v)} <span :if={delta(c.delta) != ""} class="small muted">{delta(c.delta)}</span></td></tr>
          <tr :for={p <- @data.prov ++ @data.params} :if={p.differs} class="differs"><th class="ell">{p.key}</th><td :for={v <- p.vals} class="ell" title={fmt(v)}>{fmt(v)}</td></tr>
        </tbody>
      </table>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
