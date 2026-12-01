defmodule Polianka.FakeJcodeSupervisor do
  @moduledoc """
  A fake jcode Elixir supervisor for host link tests: connects to the hub's host socket, sends the
  `hello` (with `token`), and answers host requests through `handler` (`frame -> body | {:error,
  code, msg} | :noreply`). Every frame it gets goes to the owner as `{:fake, pid, frame}`; the
  hello reply as `{:fake_hello, pid, frame}`. `event/3` sends an event, `close/1` disconnects.
  """
  alias JcodeProtocol.Frame

  def start(path, token, opts \\ []) do
    owner = self()
    handler = Keyword.get(opts, :handler, fn _ -> %{} end)
    hello = hello_body(token, opts)
    spawn(fn -> init(owner, path, hello, handler) end)
  end

  def hello_body(token, opts \\ []) do
    %{
      "role" => "jcode",
      "server_id" => Keyword.get(opts, :server_id, "srv-1"),
      "os_pid" => Keyword.get(opts, :os_pid, 4242),
      "build_id" => "test",
      "harness_socket" => "/nonexistent/jcode.sock",
      "sessions" => Keyword.get(opts, :sessions, [])
    }
    |> then(&if(token, do: Map.put(&1, "token", token), else: &1))
  end

  def event(pid, type, body), do: send(pid, {:event, type, body})
  def close(pid), do: send(pid, :close)

  defp init(owner, path, hello, handler) do
    {:ok, sock} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false], 2_000)
    :ok = :gen_tcp.send(sock, Frame.encode!(Frame.req("j-1", "hello", hello)))

    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, line} ->
        {:ok, f} = Frame.decode(String.trim_trailing(line, "\n"))
        send(owner, {:fake_hello, self(), f})
        :inet.setopts(sock, active: true)
        loop(owner, sock, handler)

      {:error, reason} ->
        send(owner, {:fake_hello, self(), {:error, reason}})
    end
  end

  defp loop(owner, sock, handler) do
    receive do
      {:tcp, ^sock, line} ->
        {:ok, f} = Frame.decode(String.trim_trailing(line, "\n"))
        send(owner, {:fake, self(), f})
        if f.kind == :req, do: reply(sock, f, handler.(f))
        loop(owner, sock, handler)

      {:tcp_closed, ^sock} ->
        send(owner, {:fake_closed, self()})

      {:event, type, body} ->
        :ok = :gen_tcp.send(sock, Frame.encode!(Frame.ev(type, body)))
        loop(owner, sock, handler)

      :close ->
        :gen_tcp.close(sock)
    end
  end

  defp reply(_sock, _f, :noreply), do: :ok
  defp reply(sock, f, {:error, code, msg}), do: :gen_tcp.send(sock, Frame.encode!(Frame.error(f.id, code, msg)))
  defp reply(sock, f, body), do: :gen_tcp.send(sock, Frame.encode!(Frame.ok(f.id, body)))
end
