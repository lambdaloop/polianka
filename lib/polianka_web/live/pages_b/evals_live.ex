defmodule PoliankaWeb.PagesB.EvalsLive do
  @moduledoc "/evals and /evals/:topic/:run : uploaded eval runs and their reports (parity row 24)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.Read.PagesB

  # live_isolated (tests) has no router params: take them from session["params"]
  defp ps(p, s), do: if(is_map(p), do: p, else: s["params"] || %{})

  @impl true
  def mount(params, session, socket) do
    case ps(params, session) do
      %{"topic" => t, "run" => r} -> run(t, r, socket)
      p -> {:ok, assign(socket, run: nil, runs: PagesB.evals(p["topic"]), load_error: nil, page_title: "Evals")}
    end
  end

  defp run(t, r, socket) do
    case PagesB.eval(t, r) do
      {:ok, e} -> {:ok, assign(socket, run: e, runs: nil, load_error: nil, page_title: "Eval " <> r)}
      _ -> {:ok, assign(socket, run: nil, runs: nil, load_error: "No such eval run.", page_title: "Eval")}
    end
  end

  defp num(m), do: m |> Enum.filter(fn {_, v} -> is_number(v) end) |> Enum.take(4)

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side}>
    <div id="evals" class="pb">
      <div class="page-head"><div><h1>{if @run, do: "Eval #{@run.run_id}", else: "Evals"}</h1><div class="sub">Uploaded evaluation runs.</div></div></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <div :if={@runs}>
        <a :for={r <- @runs} class="card pb-row" href={"/evals/#{r.topic}/#{r.run_id}"} id={"ev-#{r.run_id}"}>
          <span class="ell"><strong>{r.feature || r.run_id}</strong> <span class="small muted">{r.topic} · {r.run_id}</span></span>
          <span :for={{k, v} <- num(r.metrics)} class="chip">{k} {v}</span>
        </a>
        <p :if={@runs == []} class="muted">No eval runs uploaded.</p>
      </div>
      <div :if={@run}>
        <p><a href="/evals">← all evals</a> <span :for={{k, v} <- num(@run.metrics)} class="chip">{k} {v}</span></p>
        <div class="card md" id="report">{PoliankaWeb.SessionLive.Md.html(@run.report)}</div>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
