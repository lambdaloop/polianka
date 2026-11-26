defmodule Polianka.Wake.AutoResume do
  @moduledoc """
  Failed-turn auto-resume (port of runtime/errors.ts `AutoResume`), pure. State is a map
  `sid => %{"failures", "since", "due", "attempt", "cls", "label"}` (string keys, JSON-safe: the
  caller persists it and re-arms `due` timers after a restart). Time is ms.

  A turn of `sid` that ended errored after the host's own retries -> `failed/4`: a retryable error
  schedules resume `n` after `delays_s[n-1]` (the last value repeats) up to `max_attempts`; the
  error reaches Lili (`notify`) at once for non-retryable errors, else after `notify_after`
  failed resumes or when the attempts are used up. `started/2` (someone else ran it) drops the
  pending resume and keeps the count; `ok/2` forgets the streak.
  """

  @default %{enabled: true, delays_s: [60, 120, 300, 600], notify_after: 3, max_attempts: 8}

  def default_config, do: @default

  @doc "`auto_resume` user config (`enabled delays_s notify_after max_attempts`); invalid fields keep the default."
  def config(u) when is_map(u) do
    num = fn v, d -> if is_number(v) and v >= 0, do: floor(v), else: d end
    ds = u["delays_s"] || u[:delays_s]

    %{
      enabled: Map.get(u, "enabled", Map.get(u, :enabled)) != false,
      delays_s:
        if(is_list(ds) and ds != [] and Enum.all?(ds, &(is_number(&1) and &1 >= 0)), do: ds, else: @default.delays_s),
      notify_after: num.(u["notify_after"] || u[:notify_after], @default.notify_after),
      max_attempts: num.(u["max_attempts"] || u[:max_attempts], @default.max_attempts)
    }
  end

  def config(_), do: @default

  @doc """
  Returns `{plan, state}`. plan: `%{"attempts", "in_s", "notify", "auto_retrying", "since", "max"}`
  (`in_s` nil = no resume scheduled; `state[sid]["due"]` is when to send it).
  """
  def failed(state, sid, info, now, cfg \\ @default) do
    since_iso = &Polianka.Root.Text.iso/1

    if not cfg.enabled or not info.retryable do
      {%{
         "attempts" => 0,
         "in_s" => nil,
         "notify" => true,
         "auto_retrying" => false,
         "since" => since_iso.(now),
         "max" => cfg.max_attempts
       }, Map.delete(state, sid)}
    else
      prev = state[sid] || %{}
      failures = (prev["failures"] || 0) + 1
      since = prev["since"] || now
      give = failures > cfg.max_attempts
      in_s = if give, do: nil, else: Enum.at(cfg.delays_s, min(failures - 1, length(cfg.delays_s) - 1))
      attempts = failures - 1

      st = %{
        "failures" => failures,
        "since" => since,
        "attempt" => failures,
        "cls" => info.cls,
        "label" => info.label,
        "due" => in_s && now + round(in_s * 1000)
      }

      {%{
         "attempts" => attempts,
         "in_s" => in_s,
         "notify" => give or attempts >= cfg.notify_after,
         "auto_retrying" => in_s != nil,
         "since" => since_iso.(since),
         "max" => cfg.max_attempts
       }, Map.put(state, sid, st)}
    end
  end

  def started(state, sid), do: if(state[sid], do: put_in(state, [sid, "due"], nil), else: state)
  def ok(state, sid), do: Map.delete(state, sid)
  def pending?(state, sid), do: is_integer(get_in(state, [sid, "due"]))
  def streak(state, sid), do: get_in(state, [sid, "failures"]) || 0

  @doc "Resumes due at `now`: `[{sid, streak}]`, and the state with their `due` cleared."
  def take_due(state, now) do
    due = for {sid, s} <- state, is_integer(s["due"]) and s["due"] <= now, do: {sid, s}
    {due, Enum.reduce(due, state, fn {sid, _}, acc -> started(acc, sid) end)}
  end

  @doc "Earliest pending `due`, or nil."
  def next_due(state),
    do: state |> Map.values() |> Enum.map(& &1["due"]) |> Enum.filter(&is_integer/1) |> Enum.min(fn -> nil end)

  @doc "What an auto-resume sends: only \"resume\", no invitation to ask."
  def text(label),
    do: "Resume your task. Your last turn stopped on #{if label in [nil, ""], do: "an error", else: label}."

  def in_text(s) when s >= 90, do: "#{round(s / 60)} min"
  def in_text(s), do: "#{round(s)} s"
end
