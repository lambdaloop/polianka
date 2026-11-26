defmodule Polianka.Jcode.Ping do
  @moduledoc "H6 liveness probe of a jcode daemon: hello asking for `ready`, then one `ping` answered by `pong`."
  alias Polianka.Jcode.Daemon

  @doc """
  H6 liveness: hello asking for `ready`, then one `ping` answered by `pong`, all within `ms`.
  `:up`, `:down` (no socket / refused) or `:unknown` (no answer in time, never a reason to kill on its own).
  """
  def run(run, ms \\ 10_000) do
    opts = [:binary, active: false, packet: :line, buffer: 1_048_576]

    case :gen_tcp.connect({:local, Daemon.paths(run).api}, 0, opts, ms) do
      {:ok, s} ->
        res = ping_exchange(s, System.monotonic_time(:millisecond) + ms)
        :gen_tcp.close(s)
        res

      {:error, e} when e in [:enoent, :econnrefused] ->
        :down

      {:error, _} ->
        :unknown
    end
  end

  defp ping_exchange(s, deadline) do
    hello = %{
      v: 1,
      id: 1,
      req: "hello",
      min_version: 1,
      max_version: 1,
      client: "polianka-elixir/probe",
      caps_wanted: ["ready"]
    }

    with :ok <- :gen_tcp.send(s, JSON.encode!(hello) <> "\n"),
         :ok <- await(s, deadline, 1),
         :ok <- :gen_tcp.send(s, JSON.encode!(%{v: 1, id: 2, req: "ping"}) <> "\n"),
         :ok <- await(s, deadline, 2) do
      :up
    else
      _ -> :unknown
    end
  end

  # read lines until the reply to request `id` (ready and other events pass)
  defp await(s, deadline, id) do
    case :gen_tcp.recv(s, 0, max(deadline - System.monotonic_time(:millisecond), 0)) do
      {:ok, line} ->
        case JSON.decode(line) do
          {:ok, %{"reply_to" => ^id, "ev" => ev}} when ev in ["hello_ok", "pong"] -> :ok
          {:ok, %{"reply_to" => ^id}} -> :error
          _ -> await(s, deadline, id)
        end

      _ ->
        :error
    end
  end
end
