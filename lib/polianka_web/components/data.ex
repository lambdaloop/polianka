defmodule PoliankaWeb.Components.Data do
  @moduledoc """
  The web's one door to PoliankaWeb.Read / PoliankaWeb.Actions (docs/phase3.md, lane L3d).
  Modules are resolved at runtime (`config :polianka, :test_web_read / :test_web_actions`) so tests can
  swap in a stub. Every call is bounded (2 s, spec §10): a slow or crashing read returns
  `{:error, :timeout | reason}` and the page shows a placeholder, never a crash.
  """
  @timeout 2_000

  def read_mod, do: Polianka.Config.get(:test_web_read)
  def actions_mod, do: PoliankaWeb.ViewOnly.actions_mod(Polianka.Config.get(:test_web_actions))

  def read(fun, args) do
    # slow reads (> 200 ms) go to Polianka.SlowLog
    :telemetry.span([:polianka, :page_read], %{read: fun, via: :data}, fn ->
      {bounded(mod_for(fun), fun, args), %{read: fun, via: :data}}
    end)
  end

  # the bubble-state read lives in its own module unless the configured read module (a test stub) has it
  defp mod_for(:message_status) do
    mod = read_mod()
    stub? = Code.ensure_loaded?(mod) and function_exported?(mod, :message_status, 2)
    if stub?, do: mod, else: PoliankaWeb.Read.MessageStatus
  end

  defp mod_for(_), do: read_mod()

  # A write is never killed midway: past the cap the caller stops waiting (`{:error, :still_running}`)
  # and the action runs on in a task that outlives the page process.
  def act(fun, args, timeout \\ @timeout) do
    mod = actions_mod()
    task = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> safe_apply(mod, fun, args) end)

    case Task.yield(task, timeout) do
      {:ok, res} ->
        res

      {:exit, r} ->
        {:error, {:exit, r}}

      nil ->
        Task.ignore(task)
        {:error, :still_running}
    end
  end

  defp bounded(mod, fun, args) do
    task = Task.async(fn -> safe_apply(mod, fun, args) end)

    case Task.yield(task, @timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, res} -> res
      {:exit, r} -> {:error, {:exit, r}}
      nil -> {:error, :timeout}
    end
  end

  defp safe_apply(mod, fun, args) do
    args =
      if match?([_, o] when is_list(o), args) and Code.ensure_loaded?(mod) and not function_exported?(mod, fun, 2),
        do: Enum.take(args, 1),
        else: args

    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, length(args)) do
      case apply(mod, fun, args) do
        {:ok, _} = ok -> ok
        {:error, _} = e -> e
        other -> {:ok, other}
      end
    else
      {:error, :unavailable}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  @doc "Field of a map with atom or string keys."
  def g(nil, _), do: nil
  def g(m, k) when is_map(m) and is_atom(k), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  def g(_, _), do: nil
end
