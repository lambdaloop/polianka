defmodule Polianka.Root.Stale do
  @moduledoc """
  Stale-release detection and the idle gate (port of runtime/stale.ts: releaseIdOf, idleGate, ReleaseWatch,
  relaunchOutcome). Pure: `ReleaseWatch` is a struct advanced by `tick/2`; the caller performs the relaunch
  when the decision is `%{kind: "relaunch"}` and persists `attempts`.
  """

  @settle_ms 2 * 60_000
  @backoff_ms [30 * 60_000, 2 * 3_600_000, 8 * 3_600_000]
  @busy_status ~w(working waiting_ask errored)

  def stale_after_ms, do: Polianka.Config.get(:root_stale_ms)

  @doc "The release id of an ext checkout at …/polianka-releases/<sha>/ext, or nil."
  def release_id_of(ext_dir) do
    rel = dirname(ext_dir)
    if Path.basename(dirname(rel)) == "polianka-releases", do: Path.basename(rel), else: nil
  end

  # node path.dirname: trailing separators ignored, "." for no directory
  defp dirname(p) do
    t = String.replace(p, ~r/(?<=.)\/+$/, "")

    case Path.dirname(t) do
      "" -> "."
      d -> d
    end
  end

  @doc "Idle = nothing a restart would interrupt. View uses the TS camelCase keys."
  def idle_gate(v) do
    no = &%{idle: false, why: &1}
    sessions = v["sessions"] || []
    asks = v["openAsks"] || 0
    intents = v["openIntents"] || 0

    busy = Enum.find(sessions, &(&1["runActive"] || &1["status"] in @busy_status || (&1["bg"] || 0) > 0))

    cond do
      v["relaunching"] ->
        no.("a relaunch is already running")

      v["runActive"] ->
        no.("the manager is in a turn")

      v["piIdle"] == false ->
        no.("pi is busy")

      asks > 0 ->
        no.("#{asks} open ask#{if asks == 1, do: "", else: "s"}")

      busy ->
        no.("#{busy["name"]} is #{busy_what(busy)}")

      intents > 0 ->
        no.("#{intents} in-doubt intent#{if intents == 1, do: "", else: "s"}")

      (v["queued"] || 0) > 0 ->
        no.("manager messages are still queued")

      (v["actionsBusy"] || 0) > 0 ->
        no.("an action (deploy…) is running")

      true ->
        %{idle: true, why: nil}
    end
  end

  defp busy_what(busy) do
    cond do
      busy["runActive"] -> "in a turn"
      busy["status"] in @busy_status -> String.replace(busy["status"], "_", " ", global: false)
      true -> "running background tasks"
    end
  end

  @doc "The next root's view of the relaunch its predecessor started."
  def relaunch_outcome(p, mine) do
    if is_map(p) and p["sha"] not in [nil, ""],
      do: %{ok: mine not in [nil, ""] and mine == p["sha"], sha: p["sha"], by: p["by"], from: p["from"]},
      else: nil
  end

  defmodule ReleaseWatch do
    @moduledoc "Per-root watch of the live ext release. attempts: %{sha => %{\"n\", \"at\"}} (persist across relaunches)."
    @enforce_keys [:mine]
    defstruct mine: nil, settle_ms: nil, attempts: %{}, seen_live: nil, seen_at: 0, stale_since: 0, last: %{kind: "off"}

    @type t :: %__MODULE__{
            mine: term(),
            settle_ms: non_neg_integer() | nil,
            attempts: map(),
            seen_live: term(),
            seen_at: integer(),
            stale_since: integer(),
            last: map()
          }
  end

  def new_watch(mine, opts \\ []),
    do: %ReleaseWatch{mine: mine, settle_ms: opts[:settle_ms], attempts: opts[:attempts] || %{}}

  def stale_for_ms(%ReleaseWatch{stale_since: s}, now), do: if(s != 0, do: now - s, else: 0)
  def stale?(%ReleaseWatch{} = w, now), do: w.stale_since > 0 and stale_for_ms(w, now) > stale_after_ms()

  @doc "Advance the watch. ctx: %{now, live, auto (default true), gate (%{idle, why}, default idle)}. Returns {decision, watch}."
  def tick(%ReleaseWatch{} = w, ctx) do
    {d, w} = decide(w, ctx)
    {d, %{w | last: d}}
  end

  defp decide(w, ctx) do
    now = ctx.now
    live = ctx[:live]
    mine = w.mine

    cond do
      mine in [nil, ""] or live in [nil, ""] ->
        {%{kind: "off"}, %{w | stale_since: 0}}

      live == mine ->
        {%{kind: "current"}, %{w | stale_since: 0, seen_live: live}}

      true ->
        decide_stale(w, ctx, live, now)
    end
  end

  defp decide_stale(w, ctx, live, now) do
    w = if w.stale_since == 0, do: %{w | stale_since: now}, else: w
    w = if w.seen_live != live, do: %{w | seen_live: live, seen_at: now}, else: w
    a = w.attempts[live]

    cond do
      now - w.seen_at < (w.settle_ms || @settle_ms) ->
        {%{kind: "settling", live: live}, w}

      Map.get(ctx, :auto, true) == false ->
        {%{kind: "stale_noauto", live: live}, w}

      a && a["n"] > length(@backoff_ms) ->
        {%{kind: "gave_up", live: live}, w}

      a && now < a["at"] + Enum.at(@backoff_ms, a["n"] - 1) ->
        {%{kind: "backoff", live: live, until: a["at"] + Enum.at(@backoff_ms, a["n"] - 1)}, w}

      true ->
        g = ctx[:gate] || %{idle: true, why: nil}

        if g.idle do
          {%{kind: "relaunch", live: live},
           %{w | attempts: Map.put(w.attempts, live, %{"n" => ((a && a["n"]) || 0) + 1, "at" => now})}}
        else
          {%{kind: "busy", live: live, why: g[:why] || "busy"}, w}
        end
    end
  end
end
