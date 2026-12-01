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
  | `:host_backoff_ms` | `JCODE_SUPERVISOR_HOST_BACKOFF_MS` | 1000 |
  | `:host_backoff_max_ms` | `JCODE_SUPERVISOR_HOST_BACKOFF_MAX_MS` | 30000 |
  | `:hold_ms` | `JCODE_SUPERVISOR_HOLD_MS` | 86400000 |

  `hello_timeout_ms` is both the deadline for the first `hello` after a start and the `deadline_ms` a
  `reload.begin` reply carries. The host link reconnects after `host_backoff_ms`, doubling up to
  `host_backoff_max_ms`. A `deliver` event that Rust answered `held` is dropped once it has been held for
  `hold_ms`.

  `host/2` resolves the polianka host link (channel B), which is off unless `POLIANKA_HOST_SOCK` is set.
  """

  @defaults [
    heartbeat_ms: 10_000,
    hello_timeout_ms: 30_000,
    grace_ms: 5_000,
    missed_pings: 3,
    host_backoff_ms: 1_000,
    host_backoff_max_ms: 30_000,
    hold_ms: 86_400_000
  ]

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

  @doc """
  The host link settings, or nil when there is no host. Options (tests) override the environment: `:host_sock`
  (an explicit nil disables the link), `:host_token` (else the file named by `POLIANKA_HOST_TOKEN_FILE`, read once
  and deleted, else `POLIANKA_HOST_TOKEN`), `:topic_id`, `:hub_session`, `:harness_socket`. The harness
  socket defaults to `JCODE_API_SOCKET`, else the `--socket` argument given to Rust, else "".
  """
  @spec host(keyword(), [String.t()]) :: map() | nil
  def host(opts, args) do
    case Keyword.fetch(opts, :host_sock) do
      {:ok, sock} -> sock
      :error -> System.get_env("POLIANKA_HOST_SOCK")
    end
    |> case do
      sock when is_binary(sock) and sock != "" ->
        %{
          sock: sock,
          token: host_token(opts),
          topic_id: opt_or_env(opts, :topic_id, "POLIANKA_TOPIC_ID"),
          hub_session: opt_or_env(opts, :hub_session, "POLIANKA_HUB_SESSION"),
          harness_socket: opt_or_env(opts, :harness_socket, "JCODE_API_SOCKET") || socket_arg(args) || ""
        }

      _ ->
        nil
    end
  end

  # The hub writes the token to a 0600 file named by POLIANKA_HOST_TOKEN_FILE (its environ would be
  # readable by every process of the sandbox); it is read once here and the file deleted. The plain
  # POLIANKA_HOST_TOKEN variable still works (tests, hand runs).
  defp host_token(opts) do
    case Keyword.fetch(opts, :host_token) do
      {:ok, value} ->
        value

      :error ->
        case blank_nil(System.get_env("POLIANKA_HOST_TOKEN_FILE")) do
          nil ->
            blank_nil(System.get_env("POLIANKA_HOST_TOKEN"))

          file ->
            token = with {:ok, b} <- File.read(file), do: blank_nil(String.trim(b)), else: (_ -> nil)
            File.rm(file)
            token
        end
    end
  end

  defp opt_or_env(opts, key, name) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> blank_nil(System.get_env(name))
    end
  end

  defp blank_nil(""), do: nil
  defp blank_nil(value), do: value

  defp socket_arg(["--socket", path | _]), do: path
  defp socket_arg(["--socket=" <> path | _]), do: path
  defp socket_arg([_ | rest]), do: socket_arg(rest)
  defp socket_arg([]), do: nil
end
