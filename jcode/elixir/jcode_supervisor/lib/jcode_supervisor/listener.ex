defmodule JcodeSupervisor.Listener do
  @moduledoc """
  Listens on the supervisor socket (a Unix socket) and hands each accepted connection to the parent:
  the socket's owner becomes the parent, which then receives `{:accepted, socket}` and switches it to active mode.
  The accept loop ends when the listen socket is closed.
  """

  @doc "Listens on `path` (a stale file there is removed first) and returns the listen socket."
  @spec listen(String.t()) :: {:ok, :gen_tcp.socket()} | {:error, term()}
  def listen(path) do
    File.rm(path)
    :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false, packet: :raw, backlog: 16])
  end

  @doc "Starts the accept loop, linked to the caller, which receives the connections."
  @spec start_link(:gen_tcp.socket()) :: pid()
  def start_link(listen_socket) do
    parent = self()
    spawn_link(fn -> loop(listen_socket, parent) end)
  end

  defp loop(listen_socket, parent) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, socket} ->
        case :gen_tcp.controlling_process(socket, parent) do
          :ok -> send(parent, {:accepted, socket})
          {:error, _} -> :gen_tcp.close(socket)
        end

        loop(listen_socket, parent)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        Process.sleep(100)
        loop(listen_socket, parent)
    end
  end
end
