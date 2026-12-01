defmodule Polianka.Host.Conn do
  @moduledoc """
  One jcode supervisor connected to the host socket (channel B of the jcode protocol).

  The first frame must be a `hello` request with role `jcode` and the launch token the hub issued
  (`POLIANKA_HOST_TOKEN`); a missing or unknown token gets an error reply and the socket is closed.
  The run, topic and hub session of the connection come from the token only. After the hello the
  connection forwards `jcode.state`, `session.opened` and `session.closed` events to
  `Polianka.Host.Registry` and carries the host's requests (`jcode.stop`, `work.list`) with
  `request/4`. Requests the jcode side sends get `unknown_type`; unknown events are ignored.
  """
  use GenServer, restart: :temporary
  require Logger

  alias JcodeProtocol.{Frame, Lines, Schema}
  alias Polianka.Host.Registry

  @hello_ms 10_000

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Hands an accepted socket to the connection (after `:gen_tcp.controlling_process/2`)."
  @spec go(pid, :gen_tcp.socket()) :: :ok
  def go(pid, sock) do
    send(pid, {:go, sock})
    :ok
  end

  @doc """
  Sends a request of `type` with `body` to the jcode side and waits up to `timeout` ms for the
  reply: `{:ok, body}`, `{:error, {code, message}}` (an error reply), `{:error, :timeout}` or
  `{:error, :closed}` (the socket closed first).
  """
  @spec request(pid, String.t(), map, timeout) :: {:ok, map} | {:error, term}
  def request(pid, type, body, timeout) do
    GenServer.call(pid, {:request, type, body, timeout}, timeout + 1_000)
  catch
    :exit, {:noproc, _} -> {:error, :closed}
    :exit, {:normal, _} -> {:error, :closed}
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {{:shutdown, _}, _} -> {:error, :closed}
    :exit, {:shutdown, _} -> {:error, :closed}
    # any other exit (the connection crashed): never take the caller down with it
    :exit, _ -> {:error, :closed}
  end

  @impl true
  def init(opts) do
    timer = Process.send_after(self(), :hello_timeout, Keyword.get(opts, :hello_ms, @hello_ms))
    {:ok, %{sock: nil, buf: Lines.new(), run: nil, pending: %{}, n: 0, hello_timer: timer}}
  end

  @impl true
  def handle_call({:request, _type, _body, _timeout}, _from, %{run: nil} = st),
    do: {:reply, {:error, :closed}, st}

  def handle_call({:request, type, body, timeout}, from, st) do
    id = "h-#{st.n + 1}"

    case send_frame(st.sock, Frame.req(id, type, body)) do
      :ok ->
        tref = Process.send_after(self(), {:req_timeout, id}, timeout)
        {:noreply, %{st | n: st.n + 1, pending: Map.put(st.pending, id, {from, tref, type})}}

      {:error, _} ->
        {:stop, :normal, {:error, :closed}, st}
    end
  end

  @impl true
  def handle_info({:go, sock}, st) do
    :ok = :inet.setopts(sock, active: :once)
    {:noreply, %{st | sock: sock}}
  end

  def handle_info({:tcp, sock, data}, %{sock: sock} = st), do: on_data(sock, data, st)

  def handle_info({:tcp_closed, sock}, %{sock: sock} = st), do: {:stop, :normal, st}
  def handle_info({:tcp_error, sock, _}, %{sock: sock} = st), do: {:stop, :normal, st}

  def handle_info(:hello_timeout, %{run: nil} = st) do
    Logger.warning("host link: no hello within #{@hello_ms} ms, closing")
    {:stop, :normal, st}
  end

  def handle_info(:hello_timeout, st), do: {:noreply, st}

  def handle_info({:req_timeout, id}, st), do: {:noreply, req_timeout(id, st)}

  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st) do
    for {_id, {from, tref, _}} <- st.pending do
      Process.cancel_timer(tref)
      GenServer.reply(from, {:error, :closed})
    end

    if st.sock, do: :gen_tcp.close(st.sock)
    :ok
  end

  # -- frames -------------------------------------------------------------------------------------

  defp on_data(sock, data, st) do
    case Lines.split(st.buf, data) do
      {:ok, lines, buf} ->
        case Enum.reduce_while(lines, {:cont, %{st | buf: buf}}, &line/2) |> unwrap() do
          {:close, st} ->
            {:stop, :normal, st}

          st ->
            :ok = :inet.setopts(sock, active: :once)
            {:noreply, st}
        end

      {:error, reason} ->
        Logger.warning("host link: closing #{who(st)}: #{inspect(reason)}")
        {:stop, :normal, st}
    end
  end

  defp req_timeout(id, st) do
    case Map.pop(st.pending, id) do
      {{from, _tref, _type}, pending} ->
        GenServer.reply(from, {:error, :timeout})
        %{st | pending: pending}

      {nil, _} ->
        st
    end
  end

  defp unwrap({:cont, st}), do: st
  defp unwrap({:close, st}), do: {:close, st}

  defp line(raw, {:cont, st}) do
    case Frame.decode(raw) do
      {:ok, frame} ->
        case frame(frame, st) do
          {:ok, st} -> {:cont, {:cont, st}}
          {:close, st} -> {:halt, {:close, st}}
        end

      {:error, reason} when st.run == nil ->
        Logger.warning("host link: bad first frame #{inspect(reason)}, closing")
        {:halt, {:close, st}}

      {:error, reason} ->
        Logger.warning("host link: #{who(st)} sent a bad frame: #{inspect(reason)}")
        {:cont, {:cont, st}}
    end
  end

  defp frame(%Frame{kind: :req, type: "hello"} = f, %{run: nil} = st), do: hello(f, st)

  defp frame(%Frame{kind: :req, id: id, type: type}, %{run: nil} = st) do
    send_frame(st.sock, Frame.error(id, "bad_request", "expected hello, got #{inspect(type)}"))
    {:close, st}
  end

  defp frame(%Frame{}, %{run: nil} = st), do: {:close, st}

  defp frame(%Frame{kind: :ev, type: type, body: body}, st)
       when type in ["jcode.state", "session.opened", "session.closed"] do
    case Schema.validate_body(type, :ev, body) do
      :ok -> Registry.event(st.run, type, body)
      {:error, errs} -> Logger.warning("host link: #{who(st)} bad #{type}: #{inspect(errs)}")
    end

    {:ok, st}
  end

  defp frame(%Frame{kind: :ev}, st), do: {:ok, st}

  defp frame(%Frame{kind: :req, id: id, type: type}, st) do
    send_frame(st.sock, Frame.error(id, "unknown_type", "the host serves no #{inspect(type)} request"))
    {:ok, st}
  end

  defp frame(%Frame{kind: :res} = f, st), do: response(f, st)

  # the hello: validated, then bound to its token's run
  defp hello(%Frame{id: id, body: body} = f, st) do
    with :ok <- valid(f),
         {:ok, entry} <- Registry.claim(body["token"], body) do
      Process.cancel_timer(st.hello_timer)
      :ok = send_frame(st.sock, Frame.ok(id, %{"role" => "jcode", "host_pid" => os_pid()}))
      Logger.info("host link: #{entry.run} connected (topic #{entry.topic_id}, session #{entry.session_id})")
      {:ok, %{st | run: entry.run}}
    else
      {:error, reason} ->
        Logger.warning("host link: refused hello: #{refusal(reason)}")
        send_frame(st.sock, Frame.error(id, error_code(reason), refusal(reason)))
        {:close, st}
    end
  end

  defp response(%Frame{id: id} = f, st) do
    case Map.pop(st.pending, id) do
      {{from, tref, type}, pending} ->
        Process.cancel_timer(tref)
        GenServer.reply(from, result(f, type))
        {:ok, %{st | pending: pending}}

      {nil, _} ->
        {:ok, st}
    end
  end

  defp result(%Frame{ok: true, body: body}, type) do
    body = body || %{}

    case Schema.validate_body(type, :res, body) do
      :ok -> {:ok, body}
      {:error, errs} -> {:error, {"bad_request", "bad #{type} reply: #{inspect(errs)}"}}
    end
  end

  defp result(%Frame{error: %{"code" => code} = e}, _type), do: {:error, {code, e["message"] || ""}}
  defp result(%Frame{}, _type), do: {:error, {"internal", "malformed reply"}}

  defp valid(frame) do
    case Schema.validate_message(frame) do
      :ok -> if frame.body["role"] == "jcode", do: :ok, else: {:error, :not_jcode}
      {:error, errs} -> {:error, {:invalid, errs}}
    end
  end

  defp refusal(:unknown_token), do: "unknown or missing launch token"
  defp refusal(:duplicate), do: "this run is already connected"
  defp refusal(:not_running), do: "host link is shutting down"
  defp refusal(:not_jcode), do: "the host socket takes role jcode only"
  defp refusal({:invalid, errs}), do: "invalid hello: #{inspect(errs)}"

  defp error_code(:duplicate), do: "duplicate"
  defp error_code(:not_running), do: "shutting_down"
  defp error_code(_), do: "bad_request"

  defp send_frame(sock, frame), do: :gen_tcp.send(sock, Frame.encode!(frame))

  defp who(%{run: nil}), do: "unidentified connection"
  defp who(%{run: run}), do: run

  defp os_pid, do: String.to_integer(System.pid())
end
