defmodule PoliankaWeb.TopicSocket do
  @moduledoc """
  `/ws/topic`: one connection per topic node, the hub side of `Polianka.TopicLink.Proto`. A Plug placed in the
  endpoint after `EdgeSocket`. It answers nothing (the conn passes through) while the config key
  `topic_link_enabled` is false. All decisions go through `Polianka.TopicLink.Hub`; this process only parses frames and
  pushes replies.

  First frame `hello` (required within 10 s). Order of checks: protocol version (N and N-1, else `nack proto` and
  close 4003), pairing token with the alias equal to the hello's `home` (else close 4002), then `Hub.register`.
  Close codes: 1001 hello_timeout|idle_timeout, 4000 bad_frame, 4001 superseded, 4002 auth, 4003 proto,
  4004 not_home|stale_owner.
  """
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["ws", "topic"]} = conn, opts) do
    if enabled?(), do: upgrade(conn, opts), else: conn
  end

  def call(conn, _opts), do: conn

  def enabled?, do: Polianka.Config.get(:topic_link_enabled) == true

  defp upgrade(conn, opts) do
    conn
    |> WebSockAdapter.upgrade(PoliankaWeb.TopicSocket.Conn, Map.new(opts),
      timeout: :infinity,
      max_frame_size: 256 * 1_048_576,
      compress: false
    )
    |> Plug.Conn.halt()
  end
end

defmodule PoliankaWeb.TopicSocket.Conn do
  @moduledoc "WebSock handler for one `/ws/topic` connection (see PoliankaWeb.TopicSocket)."
  @behaviour WebSock
  require Logger
  alias Polianka.Topic.HostAuth
  alias Polianka.TopicLink.{Hub, Proto}

  defp opt(st, k, d),
    do: Map.get(st.opts, k) || Polianka.Config.module_opts(PoliankaWeb.TopicSocket) |> Keyword.get(k, d)

  @impl WebSock
  def init(opts) do
    st = %{opts: opts, topic: nil, hub: Map.get(opts, :hub, Hub), last_rx: now()}
    Process.send_after(self(), :hello_timeout, opt(st, :hello_timeout_ms, 10_000))
    {:ok, st}
  end

  @impl WebSock
  def handle_in({data, opcode: :text}, st) do
    st = %{st | last_rx: now()}

    case Proto.decode(data) do
      {:ok, f} -> frame(f["t"], f, st)
      {:error, _} -> close(4000, "bad_frame", st)
    end
  end

  def handle_in(_, st), do: close(4000, "bad_frame", st)

  @impl WebSock
  def handle_control(_, st), do: {:ok, %{st | last_rx: now()}}

  defp frame("hello", f, %{topic: nil} = st) do
    cond do
      not Proto.supported?(f["proto"]) ->
        refuse(Proto.nack("proto"), 4003, "proto_unsupported", st)

      not is_binary(f["home"]) or not is_binary(f["topic"]) or HostAuth.check(f["token"], f["home"]) == :error ->
        Logger.warning("topic link auth failure for #{inspect(f["topic"])} from #{inspect(f["home"])}")
        close(4002, "auth", st)

      true ->
        register(Map.delete(f, "token"), st)
    end
  end

  defp frame(_, _, %{topic: nil} = st), do: close(4000, "hello_required", st)
  defp frame(t, f, st), do: live(t, f, st)

  defp live("events", %{"events" => evs, "from_seq" => from}, st) when is_list(evs) and is_integer(from) do
    Hub.events(st.hub, st.topic, self(), from, evs)
    {:ok, st}
  end

  defp live("status", f, st) do
    Hub.status(st.hub, st.topic, self(), Map.drop(f, ["t"]))
    {:ok, st}
  end

  defp live("cmd_result", %{"cmd_id" => id, "status" => status} = f, st) do
    Hub.cmd_result(st.hub, st.topic, self(), id, {status, f["result"]})
    {:ok, st}
  end

  defp live("appended", %{"id" => id} = f, st) do
    Hub.appended(st.hub, st.topic, self(), id, Map.drop(f, ["t", "id"]))
    {:ok, st}
  end

  # lane G: a node's answer to a hub question (copy check), and a node's question to the hub (records over the link)
  defp live("answer", %{"id" => id} = f, st) when is_binary(id) do
    Hub.answered(st.hub, st.topic, self(), f)
    {:ok, st}
  end

  defp live("ask", %{"id" => id, "q" => q} = f, st) when is_binary(id) and is_binary(q) do
    Hub.asked(st.hub, st.topic, self(), f)
    {:ok, st}
  end

  # in-flight text and tool events of a session the node runs: straight to the pages, the hub process is not involved
  defp live("live", %{"sid" => sid, "ev" => %{} = ev}, st) when is_binary(sid) do
    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:" <> sid, {:stream, sid, ev})
    {:ok, st}
  end

  # a blob a node session attached: kept in the hub's store (hashing and file write here, not in the Hub process)
  defp live("blob_put", %{"id" => id, "sha256" => sha} = f, st), do: blob_reply(keep_blob(sha, f), id, sha, st)

  defp live("topic_register", %{"id" => id}, st) do
    Hub.topic_register(st.hub, st.topic, self(), id)
    {:ok, st}
  end

  defp live(_, _, st), do: close(4000, "bad_frame", st)

  defp blob_reply(kept, id, sha, st) do
    case kept do
      :ok ->
        {:push, [txt(Proto.ack(nil, [id]))], st}

      {:drop, reason} ->
        Logger.error("topic link #{st.topic}: blob #{sha} dropped: #{reason}")
        {:push, [txt(Proto.ack(nil, [id]))], st}

      {:error, e} ->
        Logger.error("topic link #{st.topic}: blob #{sha} not kept, the node sends it again: #{inspect(e)}")
        {:ok, st}
    end
  end

  defp keep_blob(sha, f) do
    with data when is_binary(data) <- f["data"] || {:drop, "no data"},
         {:ok, bytes} <- Base.decode64(data) |> ok_or({:drop, "bad base64"}),
         true <- Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == sha || {:drop, "sha256 mismatch"},
         {:ok, ^sha} <- blob_put(bytes, f["mime"]) do
      :ok
    end
  end

  defp blob_put(bytes, mime),
    do: Polianka.Blobs.put(bytes, store: Polianka.Config.get(:test_blob_store), origin: "topic_node", mime: mime)

  defp ok_or({:ok, _} = ok, _), do: ok
  defp ok_or(_, err), do: err

  defp register(f, st) do
    case Hub.register(st.hub, f["topic"], self(), f) do
      {:ok, frames} ->
        Process.send_after(self(), :idle_check, opt(st, :idle_ms, 30_000))
        {:push, Enum.map(frames, &txt/1), %{st | topic: f["topic"]}}

      {:nack, reason, text} ->
        refuse(Proto.nack(reason, text), if(reason in ["proto", "unsupported"], do: 4003, else: 4004), reason, st)
    end
  end

  @impl WebSock
  def handle_info({:topic_push, f}, st), do: {:push, txt(f), st}
  def handle_info(:superseded, st), do: close(4001, "superseded", st)
  def handle_info(:hello_timeout, %{topic: nil} = st), do: close(1001, "hello_timeout", st)

  def handle_info(:idle_check, st) do
    idle = opt(st, :idle_ms, 30_000)

    if now() - st.last_rx > idle do
      close(1001, "idle_timeout", st)
    else
      Process.send_after(self(), :idle_check, idle)
      {:ok, st}
    end
  end

  def handle_info(_, st), do: {:ok, st}

  defp txt(f), do: {:text, Proto.encode(f)}
  defp refuse(nack, code, reason, st), do: {:stop, :normal, {code, reason}, [txt(nack)], st}
  defp close(code, reason, st), do: {:stop, :normal, {code, reason}, st}
  defp now, do: System.monotonic_time(:millisecond)
end
