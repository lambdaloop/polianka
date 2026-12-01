defmodule JcodeSupervisor.Config do
  @moduledoc """
  Timings. Each comes from the start option, else the environment variable, else the application env, else the
  default:

  | option | environment variable | default |
  |---|---|---|
  | `:heartbeat_ms` | `JCODE_SUPERVISOR_HEARTBEAT_MS` | 10000 |
  | `:hello_timeout_ms` | `JCODE_SUPERVISOR_HELLO_TIMEOUT_MS` | 30000 |
  | `:grace_ms` | `JCODE_SUPERVISOR_GRACE_MS` | 5000 |
  | `:missed_pings` | `JCODE_SUPERVISOR_MISSED_PINGS` | 3 |

  `hello_timeout_ms` is both the deadline for the first `hello` after a start and the `deadline_ms` a
  `reload.begin` reply carries.
  """

  @defaults [heartbeat_ms: 10_000, hello_timeout_ms: 30_000, grace_ms: 5_000, missed_pings: 3]

  @doc "The defaults."
  def defaults, do: @defaults

  @doc "Resolves every timing for the given start options."
  @spec load(keyword()) :: %{atom() => pos_integer()}
  def load(opts \\ []) do
    Map.new(@defaults, fn {key, default} -> {key, value(opts, key, default)} end)
  end

  defp value(opts, key, default) do
    with nil <- Keyword.get(opts, key),
         nil <- from_env(key),
         nil <- Application.get_env(:jcode_supervisor, key) do
      default
    end
  end

  defp from_env(key) do
    name = "JCODE_SUPERVISOR_" <> String.upcase(Atom.to_string(key))

    with value when is_binary(value) <- System.get_env(name),
         {n, ""} when n > 0 <- Integer.parse(String.trim(value)) do
      n
    else
      _ -> nil
    end
  end
end
