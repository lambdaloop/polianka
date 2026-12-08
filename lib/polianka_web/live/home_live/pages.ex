defmodule PoliankaWeb.HomeLive.Pages do
  @moduledoc """
  Shared helpers for the L3c pages: Read/Actions resolution (app env `:test_web_read`/`:test_web_actions`,
  so tests can inject fakes), a 2 s bounded read that never crashes the LiveView, relative ages.
  """
  import Phoenix.Component, only: [assign: 3]
  import PoliankaWeb.Components.Data, only: [g: 2]

  @timeout 2_000

  def read_mod, do: Polianka.Config.get(:test_web_read)
  def actions_mod, do: PoliankaWeb.ViewOnly.actions_mod(Polianka.Config.get(:test_web_actions))

  @doc "Call Read.fun(args) with a 2 s cap. Returns {:ok, v} | {:error, reason}."
  def read(fun, args \\ []) do
    # slow reads (> 200 ms) go to Polianka.SlowLog
    :telemetry.span([:polianka, :page_read], %{read: fun, via: :pages}, fn ->
      {call(mod_for(fun), fun, args), %{read: fun, via: :pages}}
    end)
  end

  # the topic page's reads on a machine serving the topic go to its node (Read.Select), unless a test stub reads
  defp mod_for(fun) do
    mod = read_mod()
    if mod == PoliankaWeb.Read and fun in PoliankaWeb.Read.HomeTopic.funs(), do: PoliankaWeb.Read.Select, else: mod
  end

  def action(fun, args), do: call(actions_mod(), fun, args)

  # a read module without the opts arity (test stubs) gets the plain call
  defp call(mod, fun, [_, opts] = args) when is_list(opts) do
    if Code.ensure_loaded?(mod) and not function_exported?(mod, fun, 2),
      do: call(mod, fun, Enum.take(args, 1)),
      else: call_(mod, fun, args)
  end

  defp call(mod, fun, args), do: call_(mod, fun, args)

  defp call_(mod, fun, args) do
    task =
      Task.async(fn ->
        try do
          apply(mod, fun, args)
        rescue
          e -> {:error, Exception.message(e)}
        catch
          kind, why -> {:error, {kind, why}}
        end
      end)

    case Task.yield(task, @timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, _} = ok} -> ok
      {:ok, {:error, _} = err} -> err
      {:ok, other} -> {:error, {:bad_return, other}}
      nil -> {:error, :timeout}
      {:exit, why} -> {:error, {:exit, why}}
    end
  end

  @doc """
  Assign `key` from a read; on error assign `default` and record the error under :load_error. The errors are
  kept per key, so a later good read of the same key clears its banner while another key's error stays.
  """
  def assign_read(socket, key, fun, args, default) do
    errs = Map.get(socket.assigns, :load_errors, %{})

    case read(fun, args) do
      {:ok, v} -> socket |> assign(key, v) |> put_load_errors(Map.delete(errs, key))
      {:error, why} -> socket |> assign(key, default) |> put_load_errors(Map.put(errs, key, format_err(why)))
    end
  end

  defp put_load_errors(socket, errs) do
    socket |> assign(:load_errors, errs) |> assign(:load_error, errs |> Map.values() |> List.first())
  end

  def format_err(:timeout), do: "still loading (the store is slow); refresh in a moment"
  def format_err(:still_running), do: "Still working on it; check before trying again."
  def format_err(why) when is_binary(why), do: why
  def format_err(why), do: inspect(why)

  def subscribe(topic) do
    if pubsub_running?(), do: Phoenix.PubSub.subscribe(Polianka.PubSub, topic), else: :ok
  end

  defp pubsub_running?, do: Process.whereis(Polianka.PubSub) != nil

  def ago(nil), do: ""
  def ago(""), do: ""

  def ago(ts) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> ago(dt)
      _ -> ts
    end
  end

  def ago(%DateTime{} = dt) do
    s = max(DateTime.diff(DateTime.utc_now(), dt), 0)

    cond do
      s < 60 -> "now"
      s < 3600 -> "#{div(s, 60)}m"
      s < 86_400 -> "#{div(s, 3600)}h"
      true -> "#{div(s, 86_400)}d"
    end
  end

  def ago(other), do: to_string(other)

  @doc "Route param, or the same key from the session (live_isolated tests)."
  def param(params, session, k) when is_map(params), do: params[k] || session[k]
  def param(_params, session, k), do: session[k]

  @doc "Title of a Read.topic/1 value (nested `topic:` row) or a topic row."
  def topic_title(t, fallback) do
    row = g(t, :topic) || t
    g(row, :title) || g(row, :name) || g(row, :slug) || fallback
  end

  def idem_key, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
end
