defmodule PoliankaWeb.MonitorsLive do
  @moduledoc """
  /monitors : the records monitors page (spec c15 s2). One row per property (the 31 safety properties of
  `recs.qnt` and the generic record checks) with its status: zero, nonzero (with sample records), no data (no
  record of its kinds yet, or a card check before its cards exist) or unreadable (every store failed to read).
  Nonzero rows come first. Below: the stores read, quarantined records, machine reports, the switch table with
  shadow counts, the rollback flag, slow reads of the last day and the 24 h history of nonzero passes.

  Reads the last result of `Polianka.Records.Monitors.Server` (pushed on `"records:monitors"`, pulled every
  10 s); "run now" asks the server for a pass from a task, so the page never waits on a slow store.
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}

  alias Polianka.Records.Monitors.Server

  @refresh_ms 10_000
  @order %{nonzero: 0, unreadable: 1, zero: 2, no_data: 3}

  @impl true
  def mount(_p, _s, socket) do
    if connected?(socket) do
      Polianka.PubSubSafe.subscribe(Server.topic())
      Process.send_after(self(), :tick, @refresh_ms)
    end

    {:ok, socket |> assign(page_title: "Monitors", open: MapSet.new(), msg: nil, run_ref: nil) |> load(Server.result())}
  end

  defp load(socket, result), do: assign(socket, result: result, history: Server.history())

  @impl true
  def handle_event("run", _, socket) do
    # the pass runs in a task so a slow store never blocks the page; the result comes back as {ref, result}
    if Process.whereis(Server) do
      task = Task.async(fn -> run_now() end)
      {:noreply, assign(socket, msg: "Running…", run_ref: task.ref)}
    else
      {:noreply, assign(socket, msg: "Run failed: the monitors server is not running on this node.")}
    end
  end

  def handle_event("toggle", %{"prop" => p}, socket) do
    open = socket.assigns.open
    {:noreply, assign(socket, open: if(p in open, do: MapSet.delete(open, p), else: MapSet.put(open, p)))}
  end

  @impl true
  def handle_info({:monitors, r}, socket), do: {:noreply, load(socket, r)}

  def handle_info({ref, reply}, %{assigns: %{run_ref: ref}} = socket) do
    Process.demonitor(ref, [:flush])

    case reply do
      {:ok, r} -> {:noreply, socket |> assign(msg: "Ran at #{time(r && r.at)}.", run_ref: nil) |> load(r)}
      {:error, why} -> {:noreply, assign(socket, msg: "Run failed: " <> why, run_ref: nil)}
    end
  end

  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @refresh_ms)
    {:noreply, load(socket, Server.result() || socket.assigns.result)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp run_now do
    {:ok, Server.run_now()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, _ -> {:error, "the monitors server did not answer."}
  end

  @doc false
  def sorted(rows), do: Enum.sort_by(rows, &{Map.get(@order, &1.status, 9), &1.lane, &1.prop})

  @doc false
  def summary(nil), do: "No pass yet."

  def summary(r) do
    n = Enum.frequencies_by(r.rows, & &1.status)
    bad = Map.get(n, :nonzero, 0)

    head =
      cond do
        Map.get(n, :unreadable, 0) > 0 -> "Stores unreadable."
        bad == 0 -> "All monitors zero."
        bad == 1 -> "1 monitor nonzero."
        true -> "#{bad} monitors nonzero."
      end

    "#{head} #{Map.get(n, :zero, 0)} zero, #{Map.get(n, :no_data, 0)} no data. Last pass #{time(r.at)}."
  end

  defp time(nil), do: "never"

  defp time(ms) when is_integer(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> DateTime.truncate(:second) |> Calendar.strftime("%Y-%m-%d %H:%M:%S UTC")
  end

  defp time(other), do: to_string(other)

  defp label(:nonzero), do: "nonzero"
  defp label(:zero), do: "zero"
  defp label(:no_data), do: "no data"
  defp label(:unreadable), do: "unreadable"
  defp label(s), do: to_string(s)

  defp extras(nil), do: %{}
  defp extras(r), do: Map.get(r, :extras, %{})

  defp short(nil), do: ""
  defp short(s), do: s |> to_string() |> String.slice(0, 300)

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :x, extras(assigns.result))

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic} mainclass="mon-main" tab={nil}>
      <div class="mon" id="monitors">
        <p :if={@x[:rollback]} class="banner small" id="rollback">
          Rollback is on: every kind and topic runs the old path.
        </p>
        <div class="mon-bar">
          <p class="mon-sum" id="summary">{summary(@result)}</p>
          <button type="button" class="pill" phx-click="run" id="run-now">run now</button>
        </div>
        <p :if={@msg} class="attn-msg" id="flash-msg">{@msg}</p>
        <.props :if={@result} rows={sorted(@result.rows)} open={@open} />
        <.stores :if={@result} stores={@result.stores} />
        <.quarantined :if={@result && @result.quarantined != []} rows={@result.quarantined} />
        <.machines :if={@result && @result.machines != []} rows={@result.machines} />
        <.switches :if={(@x[:switches] || []) != []} rows={@x[:switches]} />
        <.slow :if={(@x[:slow] || %{}) != %{}} slow={@x[:slow]} />
        <.history :if={@history != []} points={@history} />
      </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  attr :rows, :list, required: true
  attr :open, :any, required: true

  defp props(assigns) do
    ~H"""
    <section id="props" class="mon-props">
    <table class="mon-table">
      <thead>
        <tr><th>property</th><th>lane</th><th>status</th><th>count</th><th>what it means</th></tr>
      </thead>
      <tbody>
        <%= for row <- @rows do %>
          <tr id={"prop-#{row.prop}"} class={"mon-#{row.status}"}>
            <td>
              <button :if={row.samples != []} type="button" class="fold" phx-click="toggle" phx-value-prop={row.prop}>
                {if row.prop in @open, do: "▾", else: "▸"} {row.prop}
              </button>
              <span :if={row.samples == []}>{row.prop}</span>
            </td>
            <td>{row.lane}</td>
            <td class="mon-status">{label(row.status)}</td>
            <td>{row.count}<small :if={row.breaches > 0} class="mut"> ({row.breaches} live)</small></td>
            <td class="mut">{row.doc}</td>
          </tr>
          <tr :if={row.prop in @open} id={"samples-#{row.prop}"} class="mon-samples">
            <td colspan="5">
              <div :for={s <- row.samples} class="mon-sample">
                <code>{s.kind}:{s.id}</code>
                <span :if={s.topic} class="mut">· {s.topic}</span>
                <span class="mut">· {s.store}</span>
                {short(s.detail)}
              </div>
            </td>
          </tr>
        <% end %>
      </tbody>
    </table>
    </section>
    """
  end

  attr :stores, :list, required: true

  defp stores(assigns) do
    ~H"""
    <section id="stores" class="mon-stores">
    <h3>Stores</h3>
    <div :for={s <- @stores} class={"mon-store mon-#{s.status}"}>
      <code>{s.id}</code>
      <span :if={s.status == :ok}>{s.records} records</span>
      <span :if={s.status != :ok}>unreadable: {s[:error]}</span>
    </div>
    </section>
    """
  end

  attr :rows, :list, required: true

  defp quarantined(assigns) do
    ~H"""
    <section id="quarantined" class="mon-quarantined">
    <h3>Quarantined ({length(@rows)})</h3>
    <div :for={q <- @rows} class="mon-q">
      <code>{q.kind}:{q.id}</code> <span class="mut">· {q.topic} · {q.store}</span> {short(q.reason)}
    </div>
    </section>
    """
  end

  attr :rows, :list, required: true

  defp machines(assigns) do
    ~H"""
    <section id="machines" class="mon-machines">
    <h3>Machine monitors</h3>
    <div :for={m <- @rows} class="mon-machine">
      <code>{m.owner}</code> <span class="mut">· {m.state} · {short(m.at)}</span>
      <span :for={{p, n} <- Enum.sort(m.counts)} :if={n > 0} class="mon-nonzero">{p} {n}</span>
    </div>
    </section>
    """
  end

  attr :rows, :list, required: true

  defp switches(assigns) do
    ~H"""
    <section id="switches" class="mon-switches">
    <h3>Switches</h3>
    <table class="mon-table">
      <thead>
        <tr><th>topic</th><th>kind</th><th>mode</th><th>applied</th><th>shadow same / differ / explained</th></tr>
      </thead>
      <tbody>
        <tr :for={s <- @rows} id={"switch-#{s.topic}-#{s.kind}"}>
          <td>{s.topic}</td>
          <td>{s.kind}</td>
          <td>{s.mode}</td>
          <td>{if s.applied, do: "yes", else: "not yet"}</td>
          <td :if={s.shadow}>{s.shadow.same} / {s.shadow.differ} / {s.shadow.explained}</td>
          <td :if={!s.shadow} class="mut">-</td>
        </tr>
      </tbody>
    </table>
    </section>
    """
  end

  attr :slow, :map, required: true

  defp slow(assigns) do
    ~H"""
    <section id="slow" class="mon-slow">
    <h3>Slow reads, last day</h3>
    <div :for={{kind, s} <- Enum.sort(@slow)} class={["mon-slowrow", s.cap_hits > 0 && "mon-nonzero"]}>
      <code>{kind}</code> {s.n} slow, max {s.max_ms} ms<span :if={s.cap_hits > 0}>, {s.cap_hits} at the cap</span>
    </div>
    </section>
    """
  end

  attr :points, :list, required: true

  defp history(assigns) do
    bad = Enum.count(assigns.points, fn {_, n, _} -> n > 0 end)
    assigns = assign(assigns, bad: bad, n: length(assigns.points))

    ~H"""
    <section id="history" class="mon-history">
    <h3>Last 24 h</h3>
    <p>{@n} passes, {@bad} with a nonzero monitor.</p>
    </section>
    """
  end
end
