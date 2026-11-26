defmodule PoliankaWeb.Controls.Helpers do
  @moduledoc false
  # Shared bits for the L3b controls. `read`/`actions` assigns let tests inject fakes; production uses
  # PoliankaWeb.Read / PoliankaWeb.Actions (called through a variable so this compiles before L3d lands).

  def read_mod(assigns), do: Map.get(assigns, :read) || PoliankaWeb.Read
  def actions_mod(assigns), do: Map.get(assigns, :actions) || PoliankaWeb.Actions

  @doc "Call `fun` in a task with a 2 s cap; never crash the LiveView."
  def safe(fun, timeout \\ 2_000)
  def safe(timeout, fun) when is_integer(timeout), do: safe(fun, timeout)

  def safe(fun, timeout) do
    task =
      Task.async(fn ->
        try do
          fun.()
        rescue
          e -> {:error, Exception.message(e)}
        catch
          k, r -> {:error, {k, r}}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, res} -> res
      _ -> {:error, :timeout}
    end
  end

  def idem_key, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  def get(m, k, default \\ nil)
  def get(nil, _k, default), do: default

  def get(m, k, default) when is_map(m) do
    case Map.fetch(m, k) do
      {:ok, v} when v != nil ->
        v

      _ ->
        case Map.fetch(m, to_string(k)) do
          {:ok, v} when v != nil -> v
          _ -> default
        end
    end
  end

  def model_short(nil), do: "default model"
  def model_short(""), do: "default model"
  def model_short(m), do: m |> to_string() |> String.split("/", parts: 2) |> List.last()

  def err_text(:timeout), do: "Timed out; try again."
  def err_text(r) when is_binary(r), do: r
  def err_text(r), do: inspect(r)

  def plural(1), do: ""
  def plural(_), do: "s"
end
