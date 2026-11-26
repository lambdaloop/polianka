defmodule PoliankaWeb.Components.Jobs do
  @moduledoc """
  The ongoing-jobs marker (⧗) and the jobs popover (port of the TS hub's sidebar `sb-jobs` button, the session
  status chip `chip jobs` and templates/_jobs_pop.html). Data comes from `PoliankaWeb.Read.Jobs`.
  """
  use Phoenix.Component
  alias PoliankaWeb.Read.Jobs

  @stat %{
    "running" => "running",
    "idle" => "waiting for its helpers",
    "done" => "done",
    "failed" => "failed",
    "cancelled" => "stopped",
    "stale" => "last seen running (workstation offline)"
  }

  def stat_label(r), do: Map.get(@stat, r["dot"] || "", r["dot"] || to_string(r["status"] || ""))

  @doc "The badge of a sidebar node: its `jb` (Read.Jobs badge) or, from an older model, one built from `jobs` count."
  def of(n) when is_map(n) do
    case n[:jb] do
      %{} = b ->
        b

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

  @doc "The job list of design A for `Jobs.session_jobs/6` output (`jobs`): running jobs only, finished ones folded."
  attr :jobs, :map, required: true
  attr :on_close, :string, default: nil
  attr :tid, :string, default: nil
  attr :now, :integer, default: nil

  def pop(assigns) do
    j = assigns.jobs
    sess = j.session
    now = assigns.now || Jobs.now_s()
    c = Jobs.calm(j, now)

    assigns =
      assign(assigns,
        nid: sess["id"],
        name: sess["name"] || sess["id"],
        tid: assigns.tid || sess["topic"],
        calm: c,
        now: now,
        fold:
          [{c.n_finished_jobs, "finished today"}, {c.n_watches_done, "watches done"}]
          |> Enum.reject(fn {n, _} -> n == 0 end)
          |> Enum.map_join(" · ", fn {n, w} ->
            if(w == "watches done" and n == 1, do: "1 watch done", else: "#{n} #{w}")
          end)
      )

    ~H"""
    <dialog class="cdlg jobspop jp-a" id="jobs-dlg" aria-labelledby="jobs-dlg-h" data-live={@on_close && "1"}
      phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <h2 id="jobs-dlg-h"><span class="jp-count">{length(@calm.running)} running</span>
        <span class="jp-of">· <a href={"/n/#{@nid}"}>{@name}</a> · updated now</span></h2>
      <ul :if={@calm.running != []} class="jp-list">
        <li :for={x <- @calm.running}><.job_row job={x} nid={@nid} now={@now} /></li>
      </ul>
      <p :if={@calm.running == []} class="jp-none">Nothing running.</p>
      <.fold :if={@calm.idle != []} class="jp-idle" jobs={@calm.idle} nid={@nid} now={@now}>{length(@calm.idle)} idle {if length(@calm.idle) == 1, do: "worker", else: "workers"} · waiting for a message</.fold>
      <.fold :if={@calm.finished != []} jobs={@calm.finished} nid={@nid} now={@now}>{@fold}</.fold>
      <p :if={@jobs.older_jobs > 0} class="jp-hint"><a href={"/t/#{@tid}/watches"}>All watches</a></p>
      <p :if={@calm.running != [] or @calm.idle != [] or @calm.finished != []} class="jp-hint">Tap a job for its live output.</p>
      <form method="dialog" class="jp-actions">
        <button type="submit" class="btn" phx-click={@on_close} data-jobs-close>Close</button>
      </form>
    </dialog>
    """
  end

  attr :jobs, :list, required: true
  attr :nid, :string, required: true
  attr :now, :integer, required: true
  attr :class, :string, default: nil
  slot :inner_block, required: true

  defp fold(assigns) do
    ~H"""
    <details class={["jp-fold", @class]} phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <summary>{render_slot(@inner_block)}</summary>
      <ul class="jp-list">
        <li :for={x <- @jobs}><.job_row job={x} nid={@nid} now={@now} /></li>
      </ul>
    </details>
    """
  end

  @doc "One row of the calm list: a link to the job sheet (`/n/<nid>?job=<jid>`)."
  attr :job, :map, required: true
  attr :nid, :string, required: true
  attr :now, :integer, required: true

  def job_row(assigns) do
    x = assigns.job

    assigns =
      assign(assigns,
        href: "/n/#{assigns.nid}?" <> URI.encode_query(%{"job" => x["jid"]}),
        eta: Jobs.fmt_eta(x["eta"], assigns.now),
        quiet_for: x["quiet"] && Jobs.since(x["last_out_at"], assigns.now)
      )

    ~H"""
    <a class={["jp-row jp-job", "k-#{@job["kind"]}", @job["live"] && "live", @job["alert"] && "alert", @job["quiet"] && "quiet"]}
      href={@href} data-job-link={@nid} id={"job-" <> String.replace(@job["jid"], ~r/[^A-Za-z0-9_-]/, "-")}>
      <span class={["jp-dot", "d-#{@job["dot"]}", @job["quiet"] && "d-quiet"]} title={if @job["quiet"], do: "quiet: no output for over 10 min"}></span>
      <span class="jp-body">
        <span class="jp-top">
          <span class="jp-name">{@job["name"]}</span>
          <span class="jp-tag">{@job["kind"]}</span>
          <span class="jp-n">{if @job["elapsed_s"], do: Jobs.fmt_dur(@job["elapsed_s"])}</span>
        </span>
        <span :if={@job["last_line"] not in [nil, ""]} class="jp-last">{@job["last_line"]}</span>
        <span :if={@job["pct"] || @quiet_for || (@job["live"] && @eta)} class="jp-prog">
          <progress :if={@job["pct"]} max="100" value={@job["pct"]}></progress>
          <span :if={@job["pct"] || (@job["live"] && @eta)} class="jp-pe">{Enum.join(Enum.reject([@job["pct"] && "#{round(@job["pct"])}%", @eta], &is_nil/1), " · ")}</span>
          <span :if={@quiet_for} class="jp-quiet">quiet {Jobs.fmt_dur(@quiet_for)}</span>
        </span>
        <span :if={!@job["live"]} class="jp-sub">{@job["status"]}</span>
      </span>
    </a>
    """
  end
end
