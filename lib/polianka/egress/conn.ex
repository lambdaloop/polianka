defmodule Polianka.Egress.Conn do
  @moduledoc """
  One proxied connection: parse an HTTP CONNECT or absolute-URI request with
  line/size limits, apply the policy, connect upstream (10 s timeout), relay
  with an idle timeout. Runs in its own process.
  """
  alias Polianka.Egress.Policy
  @vsn 2

  @max_line 8192
  @max_head 32_768
  @max_lines 100
  def run(c, cfg) do
    :inet.setopts(c, packet: :line, buffer: @max_line)

    with {:ok, [req | headers]} <- read_head(c, [], 0, 0),
         {:ok, method, host, port, rest} <- parse_request(req),
         {:ok, target} <- check(cfg, host, port),
         {:ok, u} <- connect(target, host, port, cfg) do
      :inet.setopts(c, packet: :raw)

      if method == "CONNECT" do
        :gen_tcp.send(c, "HTTP/1.1 200 Connection Established\r\n\r\n")
      else
        hs = Enum.reject(headers, &String.match?(&1, ~r/^proxy-/i))
        :gen_tcp.send(u, [method, " ", rest, " HTTP/1.1\r\n", hs, "\r\n"])
      end

      relay(c, u, cfg.idle_timeout)
    else
      {:deny, host, port, why} ->
        if deny_note(cfg, host), do: event(cfg, :egress_denied, host, port, why)
        reply(c, 403, "Forbidden", deny_body(host))

      {:upstream, host, port, why} ->
        reply(c, 502, "Bad Gateway", "connect #{host}:#{port} failed: #{inspect(why)}\n")

      {:bad, why} ->
        reply(c, 400, "Bad Request", "#{why}\n")

      _ ->
        :gen_tcp.close(c)
    end
  end

  defp read_head(_c, _acc, n, _size) when n > @max_lines, do: {:bad, "too many header lines"}

  defp read_head(c, acc, n, size) do
    case :gen_tcp.recv(c, 0, Polianka.Config.get(:egress_head_ms)) do
      {:ok, line} when byte_size(line) + size > @max_head ->
        {:bad, "header too large"}

      {:ok, line} ->
        cond do
          line in ["\r\n", "\n"] and acc == [] -> read_head(c, acc, n, size)
          line in ["\r\n", "\n"] -> {:ok, Enum.reverse(acc)}
          not String.ends_with?(line, "\n") -> {:bad, "line too long"}
          true -> read_head(c, [line | acc], n + 1, size + byte_size(line))
        end

      {:error, :emsgsize} ->
        {:bad, "line too long"}

      {:error, e} ->
        {:closed, e}
    end
  end

  @doc false
  def parse_request(line) do
    case String.split(String.trim_trailing(line), " ") do
      ["CONNECT", target, "HTTP/1." <> _] ->
        case host_port(target, nil) do
          {:ok, h, p} -> {:ok, "CONNECT", h, p, nil}
          e -> e
        end

      [m, "http://" <> rest, "HTTP/1." <> _] when m in ~w(GET HEAD POST PUT PATCH DELETE OPTIONS) ->
        {auth, path} =
          case String.split(rest, "/", parts: 2) do
            [a, p] -> {a, "/" <> p}
            [a] -> {a, "/"}
          end

        case host_port(auth, 80) do
          {:ok, h, p} -> {:ok, m, h, p, path}
          e -> e
        end

      _ ->
        {:bad, "unsupported request"}
    end
  end

  defp host_port(t, default) do
    {h, p} =
      case Regex.run(~r/^\[([0-9a-fA-F:.]+)\](?::(\d+))?$/, t) do
        [_, h] ->
          {h, nil}

        [_, h, p] ->
          {h, p}

        nil ->
          case String.split(t, ":") do
            [h] -> {h, nil}
            [h, p] -> {h, p}
            _ -> {nil, nil}
          end
      end

    port = if p, do: Integer.parse(p), else: default && {default, ""}

    cond do
      h == nil or not Regex.match?(~r/^[A-Za-z0-9.\-:]{1,253}$/, h) -> {:bad, "bad host"}
      match?({n, ""} when n in 1..65535, port) -> {:ok, String.downcase(h), elem(port, 0)}
      true -> {:bad, "bad port"}
    end
  end

  @doc "403 body shown to the client (and thus the model)."
  def deny_body(host),
    do:
      ~s|polianka: #{host} is not allowed for this session. If you need it, ask Lili with hub_access_request {add:{network:"on"}, why:"<one line on why the task needs #{host}>"}.\n|

  defp deny_note(%{listener: l}, host) when is_pid(l) do
    GenServer.call(l, {:deny_note, host}, 5_000)
  catch
    :exit, _ -> true
  end

  defp deny_note(_, _), do: true

  defp use_grant(%{listener: l}, host, port) when is_pid(l) do
    GenServer.call(l, {:use_grant, host, port}, 5_000)
  catch
    :exit, _ -> :none
  end

  defp use_grant(_, _, _), do: :none

  # Returns {:ok, connect_target} (a resolved IP where we checked addresses, so a
  # second lookup cannot rebind to a private address) or an error tuple.
  defp check(cfg, host, port) do
    p = cfg.policy

    case decide_with_grant(cfg, host, port) do
      :deny ->
        {:deny, host, port, :not_listed}

      :public_only ->
        with {:ok, ip} <- public_ip(host, port) do
          event(cfg, :egress_allowed, host, port, :allow_all)
          {:ok, ip}
        end

      allowed ->
        why = if allowed == :allow, do: :listed, else: allowed

        res =
          cond do
            p.mode == :allow_all and not match?({:granted, _}, allowed) -> {:ok, host}
            Policy.ip_literal?(host) or Map.get(p, :allow_private, false) -> {:ok, host}
            true -> public_ip(host, port)
          end

        with {:ok, t} <- res do
          if p.mode == :allow_all or match?({:granted, _}, allowed), do: event(cfg, :egress_allowed, host, port, why)
          {:ok, t}
        end
    end
  end

  # a denied host may still be covered by a one-off grant held by the listener
  defp decide_with_grant(cfg, host, port) do
    case Policy.decide(cfg.policy, host, port) do
      :deny ->
        case use_grant(cfg, host, port) do
          {:ok, id} -> {:granted, id}
          :none -> :deny
        end

      d ->
        d
    end
  end

  defp public_ip(host, port) do
    cs = String.to_charlist(host)

    case :inet.getaddr(cs, :inet) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :inet.getaddr(cs, :inet6)
    end
    |> case do
      {:ok, ip} -> if Policy.private_ip?(ip), do: {:deny, host, port, :private_address}, else: {:ok, ip}
      {:error, e} -> {:upstream, host, port, e}
    end
  end

  defp connect(target, host, port, cfg) do
    t = if is_binary(target), do: String.to_charlist(target), else: target

    case :gen_tcp.connect(t, port, [:binary, active: false, nodelay: true], cfg.connect_timeout) do
      {:ok, u} -> {:ok, u}
      {:error, e} -> {:upstream, host, port, e}
    end
  end

  defp relay(c, u, idle) do
    # exit_on_close false: a peer's half-close must not close our side of the socket too
    :inet.setopts(c, active: :once, exit_on_close: false)
    :inet.setopts(u, active: :once, exit_on_close: false)
    loop(c, u, idle)
  end

  defp loop(c, u, idle) do
    receive do
      {:tcp, ^c, d} ->
        :gen_tcp.send(u, d)
        :inet.setopts(c, active: :once)
        loop(c, u, idle)

      {:tcp, ^u, d} ->
        :gen_tcp.send(c, d)
        :inet.setopts(u, active: :once)
        loop(c, u, idle)

      # a half-close (a client that sent its request and shut down its writing side) ends only
      # that direction: the other side still gets to answer
      {:tcp_closed, ^c} ->
        :gen_tcp.shutdown(u, :write)
        drain(u, c, idle)

      {:tcp_closed, ^u} ->
        :gen_tcp.shutdown(c, :write)
        drain(c, u, idle)

      {:tcp_error, _, _} ->
        done(c, u)
    after
      idle -> done(c, u)
    end
  end

  # one direction is finished: relay `from` to `to` until `from` closes too
  defp drain(from, to, idle) do
    receive do
      {:tcp, ^from, d} ->
        :gen_tcp.send(to, d)
        :inet.setopts(from, active: :once)
        drain(from, to, idle)

      {:tcp_closed, ^from} ->
        done(from, to)

      {:tcp_error, _, _} ->
        done(from, to)
    after
      idle -> done(from, to)
    end
  end

  defp done(c, u) do
    :gen_tcp.close(c)
    :gen_tcp.close(u)
  end

  defp reply(c, code, msg, body) do
    :gen_tcp.send(
      c,
      "HTTP/1.1 #{code} #{msg}\r\nContent-Type: text/plain\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"
    )

    # Half-close and drain briefly so unread request bytes do not turn the close into an RST.
    :gen_tcp.shutdown(c, :write)
    :inet.setopts(c, packet: :raw)
    drain(c, System.monotonic_time(:millisecond) + 1000)
  end

  defp drain(c, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    with true <- left > 0, {:ok, _} <- :gen_tcp.recv(c, 0, left) do
      drain(c, deadline)
    else
      _ -> :gen_tcp.close(c)
    end
  end

  defp event(cfg, type, host, port, why) do
    ev = %{type: type, session: cfg.session, host: host, port: port, reason: why, at: DateTime.utc_now()}

    try do
      cfg.on_event.(ev)
    rescue
      _ -> :ok
    end
  end
end
