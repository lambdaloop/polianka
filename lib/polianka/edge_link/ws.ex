defmodule Polianka.EdgeLink.WS do
  @moduledoc """
  Minimal RFC 6455 client over `:gen_tcp` / `:ssl` (no extra dependency): upgrade handshake,
  masked client frames, frame decoding (text, binary, close, ping, pong; continuation frames
  are reassembled). Used by `Polianka.EdgeLink.Client`; swap for Mint.WebSocket if it is added.
  """
  import Bitwise
  require Logger

  @doc "Connect and upgrade. Returns `{:ok, {mod, sock}, rest}` (socket in passive mode)."
  def connect(url, timeout \\ 5_000, o \\ []) do
    u = URI.parse(url)

    {mod, opts} =
      case u.scheme do
        "wss" -> {:ssl, tls_opts(u.host, Keyword.get(o, :tls_verify, true))}
        _ -> {:gen_tcp, []}
      end

    port = u.port || if(mod == :ssl, do: 443, else: 80)
    path = (u.path || "/") <> if(u.query, do: "?" <> u.query, else: "")
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    sopts = [:binary, active: false, nodelay: true, send_timeout: timeout, send_timeout_close: true] ++ opts

    with {:ok, s} <- mod.connect(String.to_charlist(u.host), port, sopts, timeout),
         :ok <-
           mod.send(s, [
             "GET ",
             path,
             " HTTP/1.1\r\nHost: ",
             u.host,
             ":",
             to_string(port),
             "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ",
             key,
             "\r\nSec-WebSocket-Version: 13\r\n\r\n"
           ]),
         {:ok, head, rest} <- read_head(mod, s, "", System.monotonic_time(:millisecond) + timeout) do
      if head =~ ~r/^HTTP\/1\.1 101/,
        do: {:ok, {mod, s}, rest},
        else:
          (
            mod.close(s)
            {:error, {:upgrade, head}}
          )
    end
  end

  @doc false
  # The hello carries the edge token, so the server certificate is checked against the system CA store
  # and the host name unless the edge is configured with `tls_verify: false`.
  def tls_opts(_host, false), do: [verify: :verify_none]

  def tls_opts(host, _) do
    [
      verify: :verify_peer,
      cacerts: system_cacerts(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ] ++ sni(host)
  end

  # an IP address is not a server name: no SNI option at all (`:disable` would also switch the host
  # check off), so ssl sends no SNI and still matches the certificate's IP SAN against the address
  defp sni(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, _} -> []
      _ -> [server_name_indication: String.to_charlist(host)]
    end
  end

  # no system CA store: the connect fails the certificate check (a clear error) instead of crashing the client
  defp system_cacerts do
    :public_key.cacerts_get()
  rescue
    e ->
      Logger.warning("edge link: no system CA store for wss: #{Exception.message(e)}")
      []
  end

  defp read_head(mod, s, buf, deadline) do
    case :binary.split(buf, "\r\n\r\n") do
      [h, rest] ->
        {:ok, h, rest}

      [_] ->
        left = deadline - System.monotonic_time(:millisecond)

        with true <- left > 0 || {:error, :timeout},
             {:ok, d} <- mod.recv(s, 0, left),
             do: read_head(mod, s, buf <> d, deadline)
    end
  end

  def setopts({:ssl, s}, o), do: :ssl.setopts(s, o)
  def setopts({:gen_tcp, s}, o), do: :inet.setopts(s, o)
  def send_frame({mod, s}, op, payload), do: mod.send(s, encode(op, payload))
  def close({mod, s}), do: mod.close(s)

  @ops %{text: 1, binary: 2, close: 8, ping: 9, pong: 10}

  def encode(op, payload) do
    payload = IO.iodata_to_binary(payload)
    mask = :crypto.strong_rand_bytes(4)
    len = byte_size(payload)

    lenb =
      cond do
        len < 126 -> <<1::1, len::7>>
        len < 65_536 -> <<1::1, 126::7, len::16>>
        true -> <<1::1, 127::7, len::64>>
      end

    [<<1::1, 0::3, @ops[op]::4>>, lenb, mask, mask_bytes(payload, mask)]
  end

  defp mask_bytes(p, <<m::32>>) do
    whole = div(byte_size(p), 4) * 4
    <<a::binary-size(^whole), tail::binary>> = p
    head = for <<w::32 <- a>>, into: <<>>, do: <<bxor(w, m)::32>>
    tl = byte_size(tail)
    <<mt::binary-size(^tl), _::binary>> = <<m::32>>
    t = :crypto.exor(tail, mt)
    head <> t
  end

  @doc "Decode as many frames as possible: `{[{op, payload}], rest, frag}`; `frag` carries a partial message."
  def decode(buf, frag \\ nil, acc \\ []) do
    case frame(buf) do
      {:ok, fin, op, payload, rest} ->
        case {op, fin, frag} do
          {0, true, {fop, parts}} -> decode(rest, nil, [{fop, IO.iodata_to_binary([parts, payload])} | acc])
          {0, false, {fop, parts}} -> decode(rest, {fop, [parts, payload]}, acc)
          {o, false, _} when o in [1, 2] -> decode(rest, {name(o), [payload]}, acc)
          {o, true, _} -> decode(rest, frag, [{name(o), payload} | acc])
        end

      :more ->
        {Enum.reverse(acc), buf, frag}
    end
  end

  defp name(1), do: :text
  defp name(2), do: :binary
  defp name(8), do: :close
  defp name(9), do: :ping
  defp name(10), do: :pong
  defp name(o), do: {:op, o}

  defp frame(<<fin::1, _::3, op::4, m::1, l::7, rest::binary>>) do
    {len, rest} =
      case {l, rest} do
        {126, <<n::16, r::binary>>} -> {n, r}
        {127, <<n::64, r::binary>>} -> {n, r}
        {126, _} -> {:more, rest}
        {127, _} -> {:more, rest}
        _ -> {l, rest}
      end

    mlen = m * 4

    case {len, rest} do
      {:more, _} ->
        :more

      {_, <<mk::binary-size(^mlen), p::binary-size(^len), r::binary>>} ->
        p = if m == 1, do: mask_bytes(p, mk), else: p
        {:ok, fin == 1, op, p, r}

      _ ->
        :more
    end
  end

  defp frame(_), do: :more
end
