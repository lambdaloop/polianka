defmodule PoliankaWeb.Components.Jobs do
  @moduledoc """
  The ongoing-jobs marker (⧗) and the jobs popover (port of the TS hub's sidebar `sb-jobs` button, the session
  status chip `chip jobs` and templates/_jobs_pop.html). Data comes from `PoliankaWeb.Read.Jobs`.
  """
  use Phoenix.Component
  alias PoliankaWeb.Read.Jobs

  @stat %{"running" => "running", "idle" => "waiting for its helpers", "done" => "done", "failed" => "failed",
    "cancelled" => "stopped", "stale" => "last seen running (workstation offline)"}

  def stat_label(r), do: Map.get(@stat, r["dot"] || "", r["dot"] || to_string(r["status"] || ""))

  @doc "The badge of a sidebar node: its `jb` (Read.Jobs badge) or, from an older model, one built from `jobs` count."
  def of(n) when is_map(n) do
    case n[:jb] do
      %{} = b -> b
      _ ->
        case n[:jobs] || 0 do
          k when is_integer(k) and k > 0 -> %{n: k, text: "⧗", tip: "#{k} job(s) running", head: "#{k} job(s) running"}
          _ -> nil
        end
    end
  end

  def of(_), do: nil

  @doc "Sidebar / home marker: a quiet ⧗ (no count) when `badge` is set; nothing otherwise."
  attr :badge, :any, required: true
  attr :nid, :string, required: true
  attr :name, :string, default: ""
  attr :class, :string, default: "sb-jobs"
  attr :tabindex, :string, default: nil

  def marker(assigns) do
    ~H"""
    <button :if={@badge} type="button" class={@class} tabindex={@tabindex} data-jobs-pop={@nid} title={@badge.tip}
      aria-label={"#{@name}: #{@badge.head} — open the job list"} aria-haspopup="dialog">⧗</button>
    """
  end

  @doc "Session status chip: ⧗ with the count."
  attr :badge, :any, required: true
  attr :nid, :string, required: true

  def chip(assigns) do
    ~H"""
    <button :if={@badge} type="button" class="chip jobs" data-jobs-pop={@nid} title={@badge.tip}
      aria-haspopup="dialog">⧗ <span class="jn">{@badge.n}</span></button>
    """
  end

  @doc "Popover body for `Jobs.session_jobs/6` output (`jobs`). `on_close` = phx-click event (optional)."
  attr :jobs, :map, required: true
  attr :on_close, :string, default: nil
  attr :tid, :string, default: nil

  def pop(assigns) do
    j = assigns.jobs
    sess = j.session
    assigns =
      assign(assigns,
        nid: sess["id"],
        name: sess["name"] || sess["id"],
        head: (j.badge && j.badge.head) || "nothing running",
        tid: assigns.tid || sess["topic"]
      )

    ~H"""
    <dialog class="cdlg jobspop" id="jobs-dlg" aria-labelledby="jobs-dlg-h">
      <h2 id="jobs-dlg-h">⧗ Jobs of <a href={"/n/#{@nid}"}>{@name}</a></h2>
      <p class="jp-head">{@head}</p>
      <div :if={@jobs.watches != []} class="jp-sec">Watches <span class="dim">{length(@jobs.watches)}</span></div>
      <ul :if={@jobs.watches != []} class="jp-list">
        <li :for={w <- @jobs.watches} class={["jp-row jp-watch", w["alert"] && "alert"]}>
          <a href={"/t/#{@tid}/watches"} class="jp-name">{w["name"]}</a>
          <span class="jp-st">{w["badge_word"]}</span>
          <progress :if={is_number(w["pct"])} max="100" value={w["pct"]}></progress><span :if={is_number(w["pct"])} class="jp-pct">{round(w["pct"])}%</span>
          <span :if={w["eta"] not in [nil, ""]} class="dim">ETA {w["eta"]}</span>
          <div :if={w["title"] not in [nil, ""]} class="jp-sub">{w["title"]}</div>
          <div :if={w["last_check_at"] not in [nil, ""]} class="jp-sub dim">last check {PoliankaWeb.HomeLive.Pages.ago(w["last_check_at"])}</div>
          <div :if={w["last_digest"] not in [nil, ""]} class="jp-sub dim">{first_line(w["last_digest"])}</div>
        </li>
      </ul>
      <div :if={@jobs.subs != []} class="jp-sec">Sub-agents and bg tasks <span class="dim">{length(@jobs.subs)}</span></div>
      <ul :if={@jobs.subs != []} class="jp-list">
        <li :for={r <- @jobs.subs} class={["jp-row jp-sub-row d-#{r["dot"]}", r["live"] && "live"]} style={"--lvl:#{r["level"] || 0}"}>
          <span class={"jp-dot d-#{r["dot"]}"}></span>
          <span class="jp-name">{if r["kind"] == "task", do: "⚙ "}{r["name"] || r["id"]}</span>
          <span class="jp-st">{stat_label(r)}</span>
          <span :if={r["elapsed_s"]} class="dim">{Jobs.fmt_elapsed(r["elapsed_s"])}</span>
          <span :if={r["kind"] == "agent" and is_number(r["cost_usd"])} class="dim">${:erlang.float_to_binary(r["cost_usd"] / 1, decimals: 2)}</span>
          <div :if={r["task_line"] != ""} class="jp-sub">{r["task_line"]}</div>
          <div :if={r["live"] and r["activity"] not in [nil, ""]} class="jp-sub dim">{r["activity"]}</div>
          <div :if={!r["live"] and r["status"] != "done" and r["reason"] not in [nil, ""]} class="jp-sub dim">{r["reason"]}</div>
        </li>
      </ul>
      <p :if={@jobs.older_jobs > 0} class="dim">{@jobs.older_jobs} older job(s): <a href={"/t/#{@tid}/watches"}>all watches</a></p>
      <p :if={@jobs.watches == [] and @jobs.subs == []} class="dim">No jobs.</p>
      <form method="dialog" class="jp-actions">
        <button type="submit" class="btn" phx-click={@on_close} data-jobs-close>Close</button>
      </form>
    </dialog>
    """
  end

  defp first_line(s), do: s |> to_string() |> String.split("\n", parts: 2) |> hd()
end
