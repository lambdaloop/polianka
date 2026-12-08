defmodule PoliankaWeb.JobSheet do
  @moduledoc """
  The job sheet of jobs dialog design A: one job's live output, opened from the calm job list and addressed by
  `?job=<jid>` on the session page `/n/:nid` (a right-hand panel on desktop, a bottom sheet on phones).

  Glue in a LiveView (the session page):

      on_mount PoliankaWeb.JobSheet
      ...
      <PoliankaWeb.JobSheet.sheet nid={@nid} job={@job_sheet} />

  The on_mount hook keeps `@job_sheet` (the jid or nil) in step with the URL and, only while a sheet is open, ticks
  every 2 s; each tick re-reads the job and its tail (`Actions.job_tail/4`) in a component async task, so a slow host
  never blocks the page. Stop (bg tasks, swarm workers) is behind a browser confirm.
  """
  use Phoenix.LiveComponent
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, send_update: 2, start_async: 3, push_patch: 2]
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.Read.Jobs

  @tick 2_000
  @lines 40
  @full_lines 500

  # ------------------------------------------------------------------ hook (host LiveView)

  def on_mount(:default, _params, _session, socket) do
    socket =
      socket
      |> Phoenix.Component.assign(job_sheet: nil, job_sheet_timer: false)
      |> attach_hook(:job_sheet_info, :handle_info, &info_hook/2)

    # handle_params hooks need a router mount (live_isolated in tests has none)
    socket = if socket.router, do: attach_hook(socket, :job_sheet_params, :handle_params, &params_hook/3), else: socket

    {:cont, socket}
  end

  @doc false
  def params_hook(params, _uri, socket) do
    jid =
      case params["job"] do
        j when is_binary(j) and j != "" -> j
        _ -> nil
      end

    socket = Phoenix.Component.assign(socket, :job_sheet, jid)
    {:cont, schedule(socket)}
  end

  @doc false
  def info_hook(:job_sheet_tick, socket) do
    socket = Phoenix.Component.assign(socket, :job_sheet_timer, false)

    if socket.assigns.job_sheet do
      send_update(__MODULE__, id: "job-sheet", tick: System.monotonic_time())
    end

    {:halt, schedule(socket)}
  end

  def info_hook(_msg, socket), do: {:cont, socket}

  defp schedule(socket) do
    if socket.assigns.job_sheet && !socket.assigns.job_sheet_timer && connected?(socket) do
      Process.send_after(self(), :job_sheet_tick, @tick)
      Phoenix.Component.assign(socket, :job_sheet_timer, true)
    else
      socket
    end
  end

  @doc "The sheet of job `job` (nil: nothing) of session `nid`."
  attr :nid, :string, required: true
  attr :job, :string, default: nil

  def sheet(assigns) do
    ~H"""
    <.live_component :if={@job} module={__MODULE__} id="job-sheet" nid={@nid} jid={@job} />
    """
  end

  # ------------------------------------------------------------------ component

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       job: nil,
       tail: nil,
       tail_src: nil,
       tail_err: nil,
       loaded: false,
       loading: false,
       full: false,
       msg: nil,
       nid: nil,
       jid: nil,
       now: Jobs.now_s()
     )}
  end

  @impl true
  def update(%{tick: _}, socket), do: {:ok, load(socket)}

  def update(assigns, socket) do
    changed = assigns[:jid] != socket.assigns.jid or assigns[:nid] != socket.assigns.nid
    socket = assign(socket, nid: assigns.nid, jid: assigns.jid)
    socket = if changed, do: assign(socket, job: nil, tail: nil, loaded: false, full: false, msg: nil), else: socket

    # the static (dead) render waits for the read; the connected one loads in a task
    socket = if changed and not connected?(socket), do: apply_load(socket, fetch(socket.assigns)), else: socket
    {:ok, if(changed and connected?(socket), do: load(socket, true), else: socket)}
  end

  defp load(socket, force \\ false) do
    if socket.assigns.loading and not force do
      socket
    else
      a = Map.take(socket.assigns, [:nid, :jid, :full])
      socket |> assign(:loading, true) |> start_async(:load, fn -> fetch(a) end)
    end
  end

  @doc false
  def fetch(%{nid: nid, jid: jid} = a) do
    with {:ok, j} <- Jobs.pop(nid),
         %{} = job <- Jobs.find_job(j, jid) do
      lines = if a[:full], do: @full_lines, else: @lines
      tail = Pages.action(:job_tail, [nid, job, lines, [timeout: 1_800]])
      {:ok, job, tail}
    else
      nil -> {:error, :gone}
      e -> e
    end
  end

  @impl true
  def handle_async(:load, {:ok, r}, socket), do: {:noreply, socket |> assign(:loading, false) |> apply_load(r)}
  def handle_async(:load, {:exit, _}, socket), do: {:noreply, assign(socket, loading: false)}

  defp apply_load(socket, r) do
    socket = assign(socket, loaded: true, now: Jobs.now_s())

    case r do
      {:ok, job, {:ok, %{lines: ls, source: src}}} -> assign(socket, job: job, tail: ls, tail_src: src, tail_err: nil)
      {:ok, job, {:error, why}} -> assign(socket, job: job, tail_err: tail_err(why))
      {:error, :gone} -> assign(socket, job: nil)
      {:error, why} -> assign(socket, tail_err: Pages.format_err(why))
      _ -> socket
    end
  end

  defp tail_err(:no_output), do: "No output captured for this job."

  defp tail_err(why) do
    w = Pages.format_err(why)

    if w =~ "unsupported host_cmd",
      do: "Live output is not available from this session's host yet.",
      else: "Output unavailable: " <> w
  end

  @impl true
  def handle_event("full", _, socket), do: {:noreply, socket |> assign(:full, !socket.assigns.full) |> load(true)}

  def handle_event("stop", _, socket) do
    %{nid: nid, jid: jid} = socket.assigns

    msg =
      case Pages.action(:job_stop, [nid, jid, [idem_key: Pages.idem_key()]]) do
        {:ok, _} ->
          "Stop sent."

        {:error, why} ->
          w = Pages.format_err(why)
          "Stop failed: " <> if(w =~ "unsupported host_cmd", do: "this session's host cannot stop jobs yet.", else: w)
      end

    {:noreply, assign(socket, :msg, msg)}
  end

  def handle_event("close", _, socket), do: {:noreply, push_patch(socket, to: "/n/#{socket.assigns.nid}")}

  # ------------------------------------------------------------------ render

  @kind %{
    "bg" => "bg task",
    "watch" => "watch",
    "worker" => "swarm worker",
    "agent" => "sub-agent",
    "land" => "land",
    "run" => "command"
  }

  def kind_label(k), do: Map.get(@kind, k, k || "job")

  @doc "\"bg task · running 11h 01m · last output 3s ago\""
  def meta(job, now) do
    st = if job["live"], do: "running", else: job["status"] || job["dot"]
    el = job["elapsed_s"] && Jobs.fmt_dur(job["elapsed_s"])

    out =
      case Jobs.since(job["last_out_at"], now) do
        nil -> nil
        s -> "last output #{Jobs.fmt_dur(s)} ago"
      end

    [kind_label(job["kind"]), Enum.join(Enum.reject([st, el], &(&1 in [nil, ""])), " "), out]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp stoppable?(job), do: job["live"] and job["kind"] in ["bg", "worker"]

  @impl true
  def render(assigns) do
    ~H"""
    <div class="jsheet-wrap" id="job-sheet">
      <.link patch={"/n/#{@nid}"} class="jsheet-scrim" aria-label="Close the job sheet" tabindex="-1"></.link>
      <section class="jsheet" role="dialog" aria-modal="false" aria-labelledby="jsheet-h" id="jsheet">
        <header class="js-head">
          <.link patch={"/n/#{@nid}"} class="js-back" data-jobs-reopen={@nid} id="jsheet-back">‹ Jobs</.link>
          <.link patch={"/n/#{@nid}"} class="js-x" aria-label="Close" id="jsheet-close">×</.link>
        </header>
        <%= if @job do %>
          <.job_body job={@job} now={@now} tail_err={@tail_err} tail_src={@tail_src} full={@full} tail={@tail} loaded={@loaded} msg={@msg} myself={@myself} />
        <% else %>
          <h2 id="jsheet-h">{@jid}</h2>
          <p class="js-meta">{if @loaded, do: "This job is no longer listed.", else: "loading…"}</p>
        <% end %>
      </section>
    </div>
    """
  end

  attr :job, :any, default: nil
  attr :now, :any, default: nil
  attr :tail_err, :any, default: nil
  attr :tail_src, :any, default: nil
  attr :full, :any, default: nil
  attr :tail, :any, default: nil
  attr :loaded, :any, default: nil
  attr :msg, :any, default: nil
  attr :myself, :any, default: nil

  defp job_body(assigns) do
    ~H"""
    <div class="js-title">
      <span class={["jp-dot", "d-#{@job["dot"]}", @job["quiet"] && "d-quiet"]}></span>
      <h2 id="jsheet-h">{@job["name"]}</h2>
    </div>
    <p class="js-meta">{meta(@job, @now)}</p>
    <div :if={@job["pct"]} class="js-prog">
      <progress max="100" value={@job["pct"]}></progress>
      <span>{round(@job["pct"])}%<span :if={Jobs.fmt_eta(@job["eta"], @now)}> · {Jobs.fmt_eta(@job["eta"], @now)}</span></span>
    </div>
    <div class="js-outhead">
      <span>Output</span>
      <span :if={@job["live"] and @tail_err == nil and @tail_src != "last check"} class="js-live">● live, following</span>
      <span :if={@tail_src == "last check"} class="js-src">last check</span>
    </div>
    <div class={["js-tail", @full && "full"]} id="jsheet-tail">
      <pre :if={@tail not in [nil, []]}>{Enum.join(@tail, "\n")}</pre>
      <pre :if={@tail in [nil, []] and @tail_err == nil} class="js-wait">{if @loaded, do: "(no output yet)", else: "loading…"}</pre>
      <p :if={@tail_err} class="js-err">{@tail_err}<span :if={@job["last_line"]}><br/>Last line: <code>{@job["last_line"]}</code></span></p>
    </div>
    <dl class="js-kv">
      <dt :if={@job["command"] not in [nil, ""]}>command</dt><dd :if={@job["command"] not in [nil, ""]}><code>{@job["command"]}</code></dd>
      <dt :if={@job["started_at"]}>started</dt><dd :if={@job["started_at"]}>{Pages.ago(@job["started_at"])} ago</dd>
      <dt :if={@job["wakes"] not in [nil, ""]}>wakes</dt><dd :if={@job["wakes"] not in [nil, ""]}>{@job["wakes"]}</dd>
      <dt :if={@job["log_path"] not in [nil, ""]}>log</dt><dd :if={@job["log_path"] not in [nil, ""]}><code>{@job["log_path"]}</code></dd>
    </dl>
    <p :if={@msg} class="js-msg" id="jsheet-msg">{@msg}</p>
    <div class="js-btns">
      <button type="button" class="btn" phx-click="full" phx-target={@myself} id="jsheet-full">{if @full, do: "Recent output", else: "Full log"}</button>
      <button :if={stoppable?(@job)} type="button" class="btn danger" phx-click="stop" phx-target={@myself} id="jsheet-stop"
        data-confirm={"Stop #{@job["name"]}? This ends the #{kind_label(@job["kind"])}."}>Stop</button>
    </div>
    """
  end
end
