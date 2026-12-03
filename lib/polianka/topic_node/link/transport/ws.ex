defmodule Polianka.TopicNode.Link.Transport.Ws do
  @moduledoc """
  `Link.Transport` over `Polianka.EdgeLink.WS`: one text message per frame. A reader task (under
  `Polianka.Tasks`) owns the receive loop of the passive socket, answers pings and tells the owner about each
  text frame and about the end of the connection. Sends happen in the caller's process.

  Options: `url` (the hub's `/ws/topic`, any credential in its query), `timeout` (connect, default 5 s),
  `tls_verify`.
  """
  @behaviour Polianka.TopicNode.Link.Transport

  alias Polianka.EdgeLink.WS

  @recv_ms 30_000

  @impl true
  def connect(opts, owner) do
    url = Keyword.fetch!(opts, :url)
    timeout = Keyword.get(opts, :timeout, 5_000)

    with {:ok, sock, rest} <- WS.connect(url, timeout, Keyword.take(opts, [:tls_verify])) do
      conn = {make_ref(), sock}

      case Task.Supervisor.start_child(Polianka.Tasks, fn -> read(owner, conn, rest, nil) end) do
        {:ok, _} ->
          {:ok, conn}

        {:error, reason} ->
          WS.close(sock)
          {:error, {:reader, reason}}
      end
    end
  end

  @impl true
  def send_frame({_, sock}, text) do
    WS.send_frame(sock, :text, text)
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  def close({_, sock}) do
    WS.close(sock)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp read(owner, {_, {mod, s}} = conn, buf, frag) do
    {frames, rest, frag} = WS.decode(buf, frag)

    case handle(frames, owner, conn) do
      :open -> recv(owner, conn, mod, s, rest, frag)
      {:closed, reason} -> send(owner, {:link_closed, conn, reason})
    end
  end

  defp recv(owner, {_, {mod, s}} = conn, mod, s, rest, frag) do
    case mod.recv(s, 0, @recv_ms) do
      {:ok, data} ->
        read(owner, conn, rest <> data, frag)

      {:error, :timeout} ->
        # a quiet link: a ping finds a dead peer (the send fails) and keeps idle proxies open
        case WS.send_frame({mod, s}, :ping, "") do
          :ok -> recv(owner, conn, mod, s, rest, frag)
          {:error, reason} -> send(owner, {:link_closed, conn, reason})
        end

      {:error, reason} ->
        send(owner, {:link_closed, conn, reason})
    end
  end

  defp handle(frames, owner, {_, sock} = conn) do
    Enum.reduce_while(frames, :open, fn
      {:text, text}, :open ->
        send(owner, {:link_frame, conn, text})
        {:cont, :open}

      {:ping, p}, :open ->
        WS.send_frame(sock, :pong, p)
        {:cont, :open}

      {:close, _}, :open ->
        {:halt, {:closed, :peer_closed}}

      _, :open ->
        {:cont, :open}
    end)
  end
end
