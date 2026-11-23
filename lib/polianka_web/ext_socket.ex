defmodule PoliankaWeb.ExtSocket do
  @moduledoc """
  `/ws/ext`, the root extension's connection (hub ingest/ws.py, wire protocol §7). A Plug placed in
  the endpoint before `Plug.Parsers`: upgrades GET /ws/ext, passes everything else through.
  One process per connection (WebSock); all topic state lives in `Polianka.Topic.Server`.

  Close codes: 1001 hello_timeout|idle_timeout, 4000 bad_frame, 4001 superseded, 4002 auth,
  4003 proto_unsupported, 4004 topic_host_conflict, 4005 too_large, 4006 topic_deleted.
  Queries (`t: "query"`): inbox, stale_topics, seen; other ops answer `not_supported` (hub query.py).
  """
  @behaviour Plug

  @text_max 4 * 1_048_576

  # ---------------------------------------------------------------- Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["ws", "ext"]} = conn, _opts) do
    conn
    |> WebSockAdapter.upgrade(PoliankaWeb.ExtSocket.Conn, %{}, timeout: :infinity, max_frame_size: @text_max * 2, compress: false)
    |> Plug.Conn.halt()
  end

  def call(conn, _opts), do: conn

end

defmodule PoliankaWeb.ExtSocket.Conn do
  @moduledoc "WebSock handler for one `/ws/ext` connection (see PoliankaWeb.ExtSocket)."
  @behaviour WebSock
  require Logger

  alias Polianka.Topic
  alias Polianka.Topic.HostAuth

  @chunk_max 1_048_576
  @max_open_blobs 4
  @text_max 4 * 1_048_576
  @batch_max 256
  @call_timeout 15_000

  defp opt(k, d), do: Application.get_env(:polianka, PoliankaWeb.ExtSocket, []) |> Keyword.get(k, d)

  # ---------------------------------------------------------------- WebSock

  @impl WebSock
  def init(_) do
    Process.send_after(self(), :hello_timeout, opt(:hello_timeout_ms, 10_000))

    {:ok,
     %{
       topic: nil,
       server: nil,
       last_rx: now(),
       buf: [],
       nbuf: 0,
       blobs: %{},
       bye: nil
     }}
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl WebSock
  def handle_in({data, opcode: :binary}, st) do
    st = %{st | last_rx: now()}

    cond do
      st.topic == nil -> close(4000, "bad_frame", st)
      byte_size(data) > @chunk_max + 40 -> close(4005, "too_large", st)
      true -> blob_chunk(data, st)
    end
  end

  def handle_in({data, opcode: :text}, st) do
    st = %{st | last_rx: now()}

    cond do
      byte_size(data) > @text_max ->
        close(4005, "too_large", st)

      true ->
        case JSON.decode(data) do
          {:ok, %{"t" => t} = f} when is_binary(t) -> frame(t, f, st)
          _ -> close(4000, "bad_frame", st)
        end
    end
  end

  # ---- handshake

  defp frame("hello", f, %{topic: nil} = st) do
    tid = get_in(f, ["topic", "id"])

    cond do
      f["proto"] not in [1, 2] ->
        close(4003, "proto_unsupported", st)

      HostAuth.check(f["token"], f["host"]) == :error ->
        Logger.warning("ext auth failure for host #{inspect(f["host"])}")
        close(4002, "auth", st)

      not (is_binary(tid) and String.starts_with?(tid, "t_")) ->
        close(4000, "bad_frame", st)

      true ->
        # replaying a topic for a hello is a burst of store calls on the single writer: at most
        # 2 run at once (Polianka.Admission), the rest queue (bounded) or are told to come back
        adm = [server: opt(:admission, Polianka.Admission)]

        case Polianka.Admission.run(tid, fn -> hello(tid, f) end, adm) do
          {:ok, {:ok, pid, frames}} ->
            Polianka.Admission.clear(tid, adm)
            Process.send_after(self(), :ping, opt(:ping_ms, 15_000))
            st = %{st | topic: tid, server: pid}
            {:push, Enum.map(frames, &{:text, JSON.encode!(&1)}), st}

          {:ok, {:error, code, reason}} when is_integer(code) ->
            close(code, reason, st)

          {:ok, other} ->
            # a store timeout: refuse this topic's hellos for a jittered 5-30 s so the root's
            # reconnects cannot keep re-triggering the replay against a busy writer
            if timeout?(other) do
              ms = Polianka.Admission.cooldown(tid, adm)
              Logger.warning("ext hello for #{tid} timed out (#{inspect(other)}), cooling down #{ms} ms")
            else
              Logger.error("ext hello for #{tid} failed: #{inspect(other)}")
            end

            close(1011, "topic_unavailable", st)

          {:error, why, retry_ms} ->
            Logger.info("ext hello for #{tid} deferred (#{why}, retry in ~#{retry_ms} ms)")
            close(1013, "try_again", st)
        end
    end
  end

  defp frame(_t, _f, %{topic: nil} = st), do: close(4000, "bad_frame", st)
  defp frame("hello", _f, st), do: close(4000, "bad_frame", st)

  # ---- events (batched: flushed when the mailbox drains or at 256)

  defp frame("event", f, st) do
    env = f["event"] || %{}
    if st.nbuf == 0, do: send(self(), :flush)
    st = %{st | buf: [env | st.buf], nbuf: st.nbuf + 1}
    if st.nbuf >= @batch_max, do: flush(st), else: {:ok, st}
  end

  defp frame("snapshot", f, st) do
    GenServer.cast(st.server, {:snapshot, self(), f})
    {:ok, st}
  end

  defp frame("cmd_result", f, st) do
    GenServer.cast(st.server, {:cmd_result, self(), f})
    {:ok, st}
  end

  defp frame("stream", %{"ev" => %{"type" => "message_end"}} = f, st) do
    case Topic.call(st.topic, {:stream, self(), f}, @call_timeout) do
      :ok ->
        relay(st.topic, f)
        {:ok, st}

      {:error, :not_current} -> close(4001, "superseded", st)
      other ->
        Logger.error("ext transcript for #{st.topic} not stored: #{inspect(other)}")
        close(1011, "store_unavailable", st)
    end
  end

  defp frame(t, f, st) when t in ["stream", "stream_hb", "stream_replay"] do
    relay(st.topic, f)
    {:ok, st}
  end

  defp frame("blob_offer", f, st) do
    sha = (f["sha256"] || "") |> String.replace_prefix("sha256:", "") |> String.downcase()
    bytes = f["bytes"]

    cond do
      not is_integer(bytes) or bytes < 0 or byte_size(sha) != 64 ->
        close(4000, "bad_frame", st)

      blob_have?(sha) ->
        push(%{"t" => "blob_have", "sha256" => sha, "offset" => bytes}, st)

      # ws.py _on_offer / blobs.offer: an offer above the upload cap is refused (offset -1)
      bytes > PoliankaWeb.Uploads.max_bytes() ->
        push(%{"t" => "blob_want", "sha256" => sha, "offset" => -1, "reason" => "too_large"}, st)

      not Map.has_key?(st.blobs, sha) and map_size(st.blobs) >= @max_open_blobs ->
        push(%{"t" => "blob_want", "sha256" => sha, "offset" => -1, "reason" => "busy"}, st)

      true ->
        case Map.fetch(st.blobs, sha) do
          {:ok, b} ->
            push(%{"t" => "blob_want", "sha256" => sha, "offset" => b.offset}, st)

          :error ->
            case open_blob(sha, bytes, f["mime"]) do
              {:ok, b} when bytes == 0 ->
                st = %{st | blobs: Map.put(st.blobs, sha, b)}
                {:push, want, st} = push(%{"t" => "blob_want", "sha256" => sha, "offset" => 0}, st)
                {:push, more, st} = finish_blob(sha, b, st)
                {:push, [want | List.wrap(more)], st}

              {:ok, b} ->
                push(%{"t" => "blob_want", "sha256" => sha, "offset" => 0}, %{st | blobs: Map.put(st.blobs, sha, b)})

              _ ->
                push(%{"t" => "blob_want", "sha256" => sha, "offset" => -1, "reason" => "unavailable"}, st)
            end
        end
    end
  end

  defp frame("ping", _f, st), do: push(%{"t" => "pong"}, st)
  defp frame("pong", _f, st), do: {:ok, st}
  defp frame("bye", f, st), do: {:ok, %{st | bye: f["reason"] || "bye"}}

  defp frame("query", f, st) do
    res =
      case Topic.call(st.topic, {:query, f["op"], f["args"] || %{}}, @call_timeout) do
        {:ok, data} -> %{"ok" => true, "data" => data}
        {:error, e} when is_binary(e) -> %{"ok" => false, "error" => e}
        _ -> %{"ok" => false, "error" => "unavailable"}
      end

    push(Map.merge(%{"t" => "query_result", "id" => f["id"]}, res), st)
  end

  defp frame(_t, _f, st), do: {:ok, st}

  defp hello(tid, f) do
    with {:ok, pid} <- Topic.ensure_started(tid),
         {:ok, frames} <- Topic.call(tid, {:hello, self(), f}, @call_timeout) do
      {:ok, pid, frames}
    end
  catch
    :exit, r -> {:exit, r}
  end

  defp timeout?(r) do
    case r do
      {:error, :timeout} -> true
      {:error, {:timeout, _}} -> true
      {:exit, {:timeout, _}} -> true
      {:exit, :timeout} -> true
      _ -> false
    end
  end

  # ---- info

  @impl WebSock
  def handle_info(:flush, st), do: flush(st)

  def handle_info(:hello_timeout, %{topic: nil} = st), do: close(1001, "hello_timeout", st)
  def handle_info(:hello_timeout, st), do: {:ok, st}

  def handle_info(:ping, st) do
    if now() - st.last_rx > opt(:idle_timeout_ms, 60_000) do
      close(1001, "idle_timeout", st)
    else
      Process.send_after(self(), :ping, opt(:ping_ms, 15_000))
      push(%{"t" => "ping"}, st)
    end
  end

  def handle_info({:ext_send, f}, st), do: push(f, st)
  def handle_info({:ext_close, code, reason}, st), do: {:stop, :normal, {code, reason}, %{st | topic: nil}}
  def handle_info(_, st), do: {:ok, st}

  @impl WebSock
  def terminate(reason, st) do
    for {_, b} <- st.blobs || %{}, do: Polianka.Blobs.abort_stream(b.w)
    if st.topic && st.server do
      r =
        case reason do
          {:shutdown, :timeout} -> "idle_timeout"
          _ -> "connection_lost"
        end

      GenServer.cast(st.server, {:conn_closed, self(), r, st.bye})
    end

    :ok
  end

  # ---------------------------------------------------------------- helpers

  defp flush(%{nbuf: 0} = st), do: {:ok, st}

  defp flush(st) do
    envs = Enum.reverse(st.buf)
    st = %{st | buf: [], nbuf: 0}

    case Topic.call(st.topic, {:ext_events, self(), envs}, @call_timeout) do
      {:ok, ack} -> push(%{"t" => "ack", "seq" => ack}, st)
      {:error, :not_current} -> {:stop, :normal, {4001, "superseded"}, %{st | topic: nil}}
      {:error, :topic_deleted} -> {:stop, :normal, {4006, "topic_deleted"}, %{st | topic: nil}}
      other ->
        Logger.error("ext events for #{st.topic} not stored: #{inspect(other)}")
        close(1011, "store_unavailable", st)
    end
  end

  defp relay(topic, f) do
    if Process.whereis(Polianka.PubSub),
      do: Phoenix.PubSub.broadcast(Polianka.PubSub, "stream:" <> topic, {:ext_stream, topic, f})
  end

  defp blob_have?(sha) do
    Topic.blobs().exists?(sha, store: Topic.store_name())
  rescue
    _ -> false
  end

  # chunks are hashed and compressed straight to a temp file in the blobs dir (Polianka.Blobs
  # streaming put): an upload is never held in memory
  defp blob_chunk(<<offset::64, shab::binary-32, data::binary>>, st) do
    sha = Base.encode16(shab, case: :lower)

    case Map.fetch(st.blobs, sha) do
      {:ok, %{offset: ^offset} = b} when offset + byte_size(data) <= b.bytes ->
        case Polianka.Blobs.write_stream(b.w, data) do
          {:ok, w} ->
            b = %{b | w: w, offset: offset + byte_size(data)}
            if b.offset < b.bytes, do: {:ok, %{st | blobs: Map.put(st.blobs, sha, b)}}, else: finish_blob(sha, b, st)

          _ ->
            restart_blob(sha, b, st)
        end

      {:ok, %{offset: ^offset} = b} ->
        # more bytes than offered: start over
        restart_blob(sha, b, st)

      {:ok, b} ->
        # out-of-order chunk: ask again from where we are
        push(%{"t" => "blob_want", "sha256" => sha, "offset" => b.offset}, st)

      :error ->
        {:ok, st}
    end
  end

  defp blob_chunk(_, st), do: close(4000, "bad_frame", st)

  defp open_blob(sha, bytes, mime) do
    with {:ok, w} <- Polianka.Blobs.open_stream(sha, store: Topic.store_name()), do: {:ok, %{bytes: bytes, mime: mime, w: w, offset: 0}}
  rescue
    e -> {:error, e}
  end

  defp finish_blob(sha, b, st) do
    st = %{st | blobs: Map.delete(st.blobs, sha)}
    mime = if is_binary(b.mime) and b.mime != "", do: b.mime, else: &PoliankaWeb.BlobController.sniff/1

    case safe_close(b, mime) do
      {:ok, ^sha} -> push(%{"t" => "blob_have", "sha256" => sha, "offset" => b.bytes}, st)
      _ -> restart_blob(sha, b, st)
    end
  end

  defp safe_close(b, mime) do
    Polianka.Blobs.close_stream(b.w, mime, store: Topic.store_name(), origin: "ext")
  rescue
    e ->
      Logger.error("blob put failed: #{inspect(e)}")
      {:error, e}
  end

  defp restart_blob(sha, b, st) do
    Polianka.Blobs.abort_stream(b.w)
    st = %{st | blobs: Map.delete(st.blobs, sha)}

    case open_blob(sha, b.bytes, b.mime) do
      {:ok, nb} -> push(%{"t" => "blob_want", "sha256" => sha, "offset" => 0}, %{st | blobs: Map.put(st.blobs, sha, nb)})
      _ -> push(%{"t" => "blob_want", "sha256" => sha, "offset" => -1, "reason" => "unavailable"}, st)
    end
  end

  defp push(f, st), do: {:push, {:text, JSON.encode!(f)}, st}
  defp close(code, reason, st), do: {:stop, :normal, {code, reason}, st}
end
