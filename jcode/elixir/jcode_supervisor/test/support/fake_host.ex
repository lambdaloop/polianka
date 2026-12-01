defmodule JcodeSupervisor.FakeHost do
  @moduledoc false
  # A stand-in for the polianka host (channel B) in tests. It listens on a unix socket, answers `hello` (refusing
  # the first `:refuse` ones) and forwards everything to the test process:
  #
  #   {:host, :hello, body}    an accepted hello      {:host, :refused, body}  a refused hello
  #   {:host, :ev, type, body} an event               {:host, :res, frame}     a response to request/3
  #   {:host, :closed}         the jcode side closed the connection

  use GenServer

  alias JcodeProtocol.{Frame, Lines}
  alias JcodeSupervisor.Listener

  def start(path, opts \\ []) do
    GenServer.start(__MODULE__, {path, self(), opts})
  end

  @doc "Sends a request to the connected jcode side; returns its id."
  def request(host, type, body), do: GenServer.call(host, {:request, type, body})

  def stop(host), do: GenServer.stop(host)

  @impl true
  def init({path, test, opts}) do
    {:ok, listen} = Listener.listen(path)
    Listener.start_link(listen)

    {:ok,
     %{
       path: path,
       test: test,
       listen: listen,
       refuse: Keyword.get(opts, :refuse, 0),
       conn: nil,
       buf: Lines.new(),
       next_id: 1
     }}
  end

  @impl true
  def handle_call({:request, type, body}, _from, state) do
    id = "q-#{state.next_id}"
    :gen_tcp.send(state.conn, Frame.encode!(Frame.req(id, type, body)))
    {:reply, id, %{state | next_id: state.next_id + 1}}
  end

  @impl true
  def handle_info({:accepted, socket}, state) do
    :inet.setopts(socket, active: true)
    {:noreply, %{state | conn: socket, buf: Lines.new()}}
  end

  def handle_info({:tcp, socket, data}, %{conn: socket} = state) do
    {:ok, frames, buf} = Lines.feed(state.buf, data)
    {:noreply, Enum.reduce(frames, %{state | buf: buf}, &frame/2)}
  end

  def handle_info({:tcp_closed, socket}, %{conn: socket} = state) do
    send(state.test, {:host, :closed})
    {:noreply, %{state | conn: nil}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.conn, do: :gen_tcp.close(state.conn)
    :gen_tcp.close(state.listen)
    File.rm(state.path)
    :ok
  end

  defp frame(%Frame{kind: :req, type: "hello", id: id, body: body}, %{refuse: n} = state) when n > 0 do
    :gen_tcp.send(state.conn, Frame.encode!(Frame.error(id, :bad_request, "unknown token")))
    send(state.test, {:host, :refused, body})
    %{state | refuse: n - 1}
  end

  defp frame(%Frame{kind: :req, type: "hello", id: id, body: body}, state) do
    reply = %{"role" => "jcode", "host_pid" => String.to_integer(System.pid())}
    :gen_tcp.send(state.conn, Frame.encode!(Frame.ok(id, reply)))
    send(state.test, {:host, :hello, body})
    state
  end

  defp frame(%Frame{kind: :ev, type: type, body: body}, state) do
    send(state.test, {:host, :ev, type, body})
    state
  end

  defp frame(%Frame{kind: :res} = f, state) do
    send(state.test, {:host, :res, f})
    state
  end

  defp frame(_other, state), do: state
end
