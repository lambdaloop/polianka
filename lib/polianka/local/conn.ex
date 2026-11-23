defmodule Polianka.Local.Conn do
  @moduledoc """
  One process per local client. JSONL framing with a line cap, a hello
  deadline, `active: :once` reads (one frame in flight, so a slow target
  backpressures the client instead of growing a mailbox), a bound on the
  target's mailbox, and a bound on this process' own outbound backlog. Writes
  use `send_timeout`, so a stuck client is dropped instead of blocking.

  Before the hello only `hello_child` and `ping` are accepted.
  """
  use GenServer, restart: :temporary
  require Logger

  @max_line 4 * 1024 * 1024
  @hello_ms 5_000
  @max_out 5_000
  @target_max_queue 2_000
  @send_timeout 5_000
  @vsn 1

  defstruct vsn: @vsn, sock: nil, buf: "", router: nil, max_line: @max_line, hello_ms: @hello_ms,
            max_out: @max_out, target_max_queue: @target_max_queue, send_timeout: @send_timeout,
            target: nil, hello: nil

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc false
  def go(pid, sock), do: GenServer.cast(pid, {:go, sock})

  @doc "Queue a frame (map) for the client. Never blocks the caller."
  def send_frame(pid, frame), do: GenServer.cast(pid, {:send, frame})

  @doc "Send an error frame and close."
  def close(pid, reason \\ nil), do: GenServer.cast(pid, {:close, reason})

  @impl true
  def init(opts) do
    {:ok,
     %__MODULE__{
       sock: nil,
       buf: "",
       router: Keyword.get(opts, :router),
       max_line: Keyword.get(opts, :max_line, @max_line),
       hello_ms: Keyword.get(opts, :hello_ms, @hello_ms),
       max_out: Keyword.get(opts, :max_out, @max_out),
       target_max_queue: Keyword.get(opts, :target_max_queue, @target_max_queue),
       send_timeout: Keyword.get(opts, :send_timeout, @send_timeout),
       target: nil,
       hello: nil
     }}
  end

  @impl true
  # struct/2 fills fields added since the old code with their defaults
  def code_change(_old, %__MODULE__{} = st, _extra), do: {:ok, struct(__MODULE__, Map.put(Map.from_struct(st), :vsn, @vsn))}
  def code_change(_old, %{} = m, _extra), do: {:ok, struct(__MODULE__, Map.put(m, :vsn, @vsn))}

  @impl true
  def handle_cast({:go, sock}, st) do
    :ok = :inet.setopts(sock, active: :once, send_timeout: st.send_timeout, send_timeout_close: true)
    Process.send_after(self(), :hello_deadline, st.hello_ms)
    {:noreply, %{st | sock: sock}}
  end

  def handle_cast({:send, frame}, st) do
    {:message_queue_len, n} = Process.info(self(), :message_queue_len)

    if n > st.max_out do
      Logger.warning("local: client backlog #{n} > #{st.max_out}, dropping connection")
      {:stop, :normal, st}
    else
      write(st, frame)
    end
  end

  def handle_cast({:close, reason}, st) do
    if reason, do: write(st, %{"t" => "error", "error" => to_string(reason)})
    {:stop, :normal, st}
  end

  @impl true
  def handle_info({:tcp, s, data}, %{sock: s} = st) do
    drain(%{st | buf: st.buf <> data})
  end

  def handle_info({:tcp_closed, s}, %{sock: s} = st), do: {:stop, :normal, st}
  def handle_info({:tcp_error, s, _}, %{sock: s} = st), do: {:stop, :normal, st}
  def handle_info(:hello_deadline, %{hello: nil} = st), do: refuse(st, "hello_timeout")
  def handle_info(:hello_deadline, st), do: {:noreply, st}
  def handle_info({:DOWN, _, :process, pid, _}, %{target: pid} = st), do: refuse(st, "session_gone")
  def handle_info(_, st), do: {:noreply, st}

  defp drain(st) do
    case :binary.split(st.buf, "\n") do
      [line, _] when byte_size(line) > st.max_line ->
        refuse(st, "line_too_long")

      [line, rest] ->
        case frame(String.trim(line), %{st | buf: rest}) do
          {:noreply, st2} -> drain(st2)
          other -> other
        end

      [_] when byte_size(st.buf) > st.max_line ->
        refuse(st, "line_too_long")

      [_] ->
        :ok = :inet.setopts(st.sock, active: :once)
        {:noreply, st}
    end
  end

  defp frame("", st), do: {:noreply, st}

  defp frame(line, st) do
    with {:ok, %{"t" => t} = f} when is_binary(t) <- JSON.decode(line),
         :ok <- validate(t, f) do
      handle_frame(t, f, st)
    else
      {:error, why} when is_binary(why) -> write_err(st, "invalid_frame", why)
      _ -> write_err(st, "invalid_frame", "not a frame object")
    end
  end

  defp validate(t, f) do
    case Polianka.Local.definition_for(t) do
      nil -> :ok
      name -> Polianka.Protocol.validate(name, f)
    end
  end

  defp handle_frame("ping", _f, st), do: write(st, %{"t" => "pong"})

  defp handle_frame("hello_child", f, %{hello: nil} = st) do
    case route(st.router, f) do
      {:ok, target, welcome} ->
        Process.monitor(target)
        st = %{st | hello: f, target: target}
        if welcome, do: write(st, welcome), else: {:noreply, st}

      {:error, why} ->
        refuse(st, why)
    end
  end

  defp handle_frame("hello_child", _f, st), do: write_err(st, "invalid_frame", "duplicate hello")
  defp handle_frame(_t, _f, %{hello: nil} = st), do: refuse(st, "hello_required")

  defp handle_frame(_t, f, st) do
    case Process.info(st.target, :message_queue_len) do
      {:message_queue_len, n} when n > st.target_max_queue ->
        refuse(st, "overloaded")

      _ ->
        send(st.target, {:local_frame, self(), f})
        {:noreply, st}
    end
  end

  defp route(nil, _), do: {:error, "no_router"}

  defp route({m, f, a}, hello) do
    apply(m, f, [hello, self() | a])
  catch
    kind, why ->
      Logger.error("local: router #{Exception.format(kind, why, __STACKTRACE__)}")
      {:error, "router_error"}
  end

  defp write(st, frame) do
    case :gen_tcp.send(st.sock, [JSON.encode!(frame), "\n"]) do
      :ok -> {:noreply, st}
      {:error, _} -> {:stop, :normal, st}
    end
  end

  defp write_err(st, err, detail), do: write(st, %{"t" => "error", "error" => err, "detail" => detail})

  defp refuse(st, why) do
    if st.sock, do: :gen_tcp.send(st.sock, [JSON.encode!(%{"t" => "error", "error" => to_string(why)}), "\n"])
    {:stop, :normal, st}
  end
end
