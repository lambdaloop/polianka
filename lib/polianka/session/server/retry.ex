defmodule Polianka.Session.Server.Retry do
  @moduledoc "Connect failure classification and the retry/backoff plan of an errored session."

  require Logger
  alias Polianka.Harness.H
  alias Polianka.Session.Budget

  @doc false
  def backoff(n, base \\ Polianka.Config.get(:test_session_backoff_base_ms))

  def backoff(0, _base), do: 0
  def backoff(n, base), do: min(base * Integer.pow(2, n - 1), 5_000)

  # H7: a failed or slow connect is a state transition into the backoff (errored, a message cuts it),
  # not a process stop: a stop dropped the in-memory queue and burned the supervisor's restart budget
  def connect_errored(d, why) do
    Logger.warning("session #{d.id}: connect failed (#{inspect(why)}), backing off")
    {:next_state, :errored, %{d | why: why}}
  end

  def transient_connect?(%{why: :connect_timeout}), do: true
  def transient_connect?(%{why: {tag, _}}) when tag in [:connect_failed, :connect_crashed], do: true
  def transient_connect?(_), do: false

  def explicit_reset(d) do
    Budget.reset(d.id)
    %{d | daemon_fails: 0, why: nil} |> Map.put(:next_attempt_at, nil) |> Map.put(:errored_attempts, 0)
  end

  @doc false
  # one line for a person: the refusal text of an ensure/daemon failure, not the nested tuple
  def short_reason(why) do
    t =
      case why do
        {:daemon_start, w} -> short_reason(w)
        {:error, w} -> short_reason(w)
        {:ensure_failed, m} when is_binary(m) -> m
        {tag, m} when is_atom(tag) and is_binary(m) -> "#{tag}: #{m}"
        m when is_binary(m) -> m
        a when is_atom(a) and a != nil -> Atom.to_string(a)
        other -> inspect(other, limit: 8)
      end

    if String.length(t) > 200, do: String.slice(t, 0, 199) <> "…", else: t
  end

  def launch_retry_ms, do: Polianka.Config.get(:test_session_launch_retry_ms)

  @doc "Retry plan for an errored session: `{:retry, delay_ms}` or `{:stop, cause}` for a non-transient cause."
  def retry_plan(d) do
    case permanent_cause(d) do
      nil ->
        n = Map.get(d, :errored_attempts, 0)
        # a transient connect failure retries quickly the first time (the old stop+restart did), then backs off
        if n == 0 and transient_connect?(d),
          do: {:retry, Polianka.Config.get(:test_session_connect_retry_ms)},
          else: {:retry, errored_delay(n)}

      why ->
        {:stop, why}
    end
  end

  @doc false
  # exponential backoff from :test_session_errored_retry_ms (30 s) to
  # :test_session_errored_retry_max_ms (30 min), +-20 % jitter
  def errored_delay(
        n,
        base \\ Polianka.Config.get(:test_session_errored_retry_ms),
        cap \\ Polianka.Config.get(:test_session_errored_retry_max_ms)
      ) do
    raw = min(base * Integer.pow(2, min(n, 20)), cap)
    min(max(round(raw * (0.8 + :rand.uniform() * 0.4)), 1), cap)
  end

  def permanent_cause(%{why: {:attach_failed, _}}), do: "attach_failed"
  def permanent_cause(%{why: {:no_tool_gate, _}}), do: "no_tool_gate"
  def permanent_cause(%{why: {:lost, _}}), do: "lost"

  def permanent_cause(d) do
    bin = H.binary(d.jcode_bin)

    cond do
      sandbox_refused?(d.role, d.sandbox) -> "sandbox_required"
      not is_binary(bin) or not executable?(bin) -> "missing_binary"
      is_binary(d.cwd) and not File.dir?(d.cwd) -> "bad_config"
      true -> nil
    end
  end

  @doc """
  J39 (TS jcode-host: "children require a working sandbox"): with `config :polianka,
  :require_child_sandbox` on, a session that is not the manager/root never starts without a
  sandbox (it parks errored with `sandbox_required`).
  """
  def sandbox_refused?(role, sandbox) do
    Polianka.Config.get(:require_child_sandbox) == true and sandbox in [nil, false, :none, "none"] and
      to_string(role) not in ["manager", "root"]
  end

  def executable?(bin) do
    case File.stat(bin) do
      {:ok, %File.Stat{type: :regular, mode: m}} -> Bitwise.band(m, 0o111) != 0
      _ -> false
    end
  end
end
