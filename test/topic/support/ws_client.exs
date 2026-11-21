defmodule Polianka.TopicTest.WsClient do
  @moduledoc "Minimal RFC 6455 client over :gen_tcp for tests (masked client frames, no extensions)."

  def connect(port, path \\ "/ws/ext") do
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], 2_000)
    key = Base.encode64(:crypto.strong_rand_bytes(16))

    req =
      "GET #{path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n\r\n"

    :ok = :gen_tcp.send(s, req)
    {:ok, resp, rest} = read_headers(s, "")
    true = String.starts_with?(resp, "HTTP/1.1 101")
    {:ok, %{sock: s, buf: rest}}
  end

  defp read_headers(s, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [h, rest] ->
        {:ok, h, rest}

      _ ->
        {:ok, d} = :gen_tcp.recv(s, 0, 2_000)
        read_headers(s, acc <> d)
    end
  end

  def send_json(c, map), do: send_frame(c, 1, JSON.encode!(map))
  def send_text(c, text), do: send_frame(c, 1, text)
  def send_binary(c, bin), do: send_frame(c, 2, bin)
  def close(c), do: send_frame(c, 8, <<1000::16>>)

  def send_frame(c, op, payload) do
    mask = :crypto.strong_rand_bytes(4)
    len = byte_size(payload)

    lenb =
      cond do
        len < 126 -> <<1::1, len::7>>
        len < 65_536 -> <<1::1, 126::7, len::16>>
        true -> <<1::1, 127::7, len::64>>
      end

    :gen_tcp.send(c.sock, [<<1::1, 0::3, op::4>>, lenb, mask, xor(payload, mask)])
  end

  defp xor(payload, <<m::binary-4>>) do
    ms = :binary.copy(m, div(byte_size(payload), 4) + 1) |> binary_part(0, byte_size(payload))
    :crypto.exor(payload, ms)
  end

  @doc "Next frame: {:text, map} | {:binary, bin} | {:close, code, reason} | :closed | :timeout."
  def recv(c, timeout \\ 2_000) do
    case parse(c.buf) do
      {:ok, frame, rest} ->
        {frame, %{c | buf: rest}}

      :more ->
        case :gen_tcp.recv(c.sock, 0, timeout) do
          {:ok, d} -> recv(%{c | buf: c.buf <> d}, timeout)
          {:error, :timeout} -> {:timeout, c}
          {:error, _} -> {:closed, c}
        end
    end
  end

  @doc "Receive until a text frame with t == type (skipping pings etc.), or a close."
  def recv_t(c, type, timeout \\ 3_000) do
    case recv(c, timeout) do
      {{:text, %{"t" => ^type} = m}, c} -> {m, c}
      {{:text, _}, c} -> recv_t(c, type, timeout)
      {{:binary, _}, c} -> recv_t(c, type, timeout)
      {other, c} -> {other, c}
    end
  end

  defp parse(<<_fin::1, _::3, op::4, 0::1, 126::7, len::16, p::binary-size(len), rest::binary>>), do: frame(op, p, rest)
  defp parse(<<_fin::1, _::3, op::4, 0::1, 127::7, len::64, p::binary-size(len), rest::binary>>), do: frame(op, p, rest)
  defp parse(<<_fin::1, _::3, op::4, 0::1, len::7, p::binary-size(len), rest::binary>>) when len < 126, do: frame(op, p, rest)
  defp parse(_), do: :more

  defp frame(1, p, rest), do: {:ok, {:text, JSON.decode!(p)}, rest}
  defp frame(2, p, rest), do: {:ok, {:binary, p}, rest}
  defp frame(8, <<code::16, reason::binary>>, rest), do: {:ok, {:close, code, reason}, rest}
  defp frame(8, _, rest), do: {:ok, {:close, 1005, ""}, rest}
  defp frame(_, _, rest), do: parse(rest) |> then(fn :more -> {:ok, :control, rest}; x -> x end)
end
