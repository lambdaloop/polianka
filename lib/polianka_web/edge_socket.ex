defmodule PoliankaWeb.EdgeSocket do
  @moduledoc """
  `/ws/edge`: one connection per edge machine (spec §9). A Plug placed in the endpoint before
  `Plug.Parsers`. All decisions go through the single writer
  `Polianka.EdgeLink.Core`; this process only parses frames and pushes replies.

  Frames (JSON text). Edge -> core: `hello {proto, token, edge}` (first frame, required),
  `evs {items: [{seq, sid, topic, ev}]}`, `stream {sid, topic, ev}` (live text delta, relayed, not stored), `ping`, 
  `check {ref, class, args}`, `tool_req` (ToolReqFrame, answered `tool_res` by
  `Polianka.Tools.Dispatch` off the writer loop), `blob {ref, sha256, data (base64) | error}`. Core -> edge:
  `welcome {ack, policy, proto}` (`proto` = the negotiated version, the edge speaks it),
  `blob_get {ref, sha256}` (lazy blob fetch, see `Polianka.EdgeLink.Core.fetch_blob/3`), `ack {seq, nacks}`, `pong`,
  `cmds {items: [{id, cmd, expires_at}]}` (answered by `command.result` events in `evs`), `policy {policy}`, `check_r {ref, ok}`.

  Auth: the host pairing token (`Polianka.Topic.HostAuth`), whose alias must equal `edge`;
  `proto` must be the current wire.json version or the previous one.
  Close codes: 1001 hello_timeout|idle_timeout, 4000 bad_frame, 4001 superseded, 4002 auth,
  4003 `proto_unsupported: edge N, core accepts A,B`, 1011 core_unavailable.
  """
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["ws", "edge"]} = conn, opts) do
    if enabled?(), do: upgrade(conn, opts), else: conn
  end

  def call(conn, _opts), do: conn

  # in-node boot (config :local_edge) serves no /ws/edge unless remote edges are allowed
  def enabled?, do: not Polianka.Config.get(:local_edge) or Polianka.Config.get(:remote_edges)

  defp upgrade(conn, opts) do
    conn
    |> WebSockAdapter.upgrade(PoliankaWeb.EdgeSocket.Conn, Map.new(opts),
      timeout: :infinity,
      max_frame_size: 16 * 1_048_576,
      compress: false
    )
    |> Plug.Conn.halt()
  end

  def versions do
    v = Polianka.Protocol.proto_version()
    [v, v - 1]
  end
end

defmodule PoliankaWeb.EdgeSocket.Conn do
  @moduledoc "WebSock handler for one `/ws/edge` connection (see PoliankaWeb.EdgeSocket)."
  @behaviour WebSock
  require Logger
  alias Polianka.Boundary.{EdgeFrame, Parse}
  alias Polianka.EdgeLink.Core
  alias Polianka.Topic.HostAuth

  defp opt(st, k, d),
    do: Map.get(st.opts, k) || Polianka.Config.module_opts(PoliankaWeb.EdgeSocket) |> Keyword.get(k, d)

  @impl WebSock
  def init(opts) do
    st = %{opts: opts, edge: nil, core: Map.get(opts, :core, Core), last_rx: now()}
    Process.send_after(self(), :hello_timeout, opt(st, :hello_timeout_ms, 10_000))
    {:ok, st}
  end

  @impl WebSock
  def handle_in({data, opcode: :text}, st) do
    st = %{st | last_rx: now()}

    case JSON.decode(data) do
      {:ok, %{} = raw} ->
        case Parse.check(:edge_frame, raw, &EdgeFrame.parse/1) do
          {:ok, %{t: t} = f} -> frame(t, EdgeFrame.to_map(f), st)
          {:error, _} -> close(4000, "bad_frame", st)
        end

      _ ->
        close(4000, "bad_frame", st)
    end
  end

  def handle_in(_, st), do: close(4000, "bad_frame", st)

  defp frame("hello", f, %{edge: nil} = st) do
    edge = f["edge"]

    cond do
      f["proto"] not in PoliankaWeb.EdgeSocket.versions() ->
        Logger.warning("edge #{inspect(edge)}: proto #{inspect(f["proto"])} refused")

        close(
          4003,
          "proto_unsupported: edge #{String.slice(inspect(f["proto"]), 0, 40)}, core accepts #{Enum.join(PoliankaWeb.EdgeSocket.versions(), ",")}",
          st
        )

      not is_binary(edge) or HostAuth.check(f["token"], edge) == :error ->
        Logger.warning("edge auth failure for #{inspect(edge)}")
        close(4002, "auth", st)

      true ->
        register(edge, f, st)
    end
  end

  defp frame(_, _, %{edge: nil} = st), do: close(4000, "hello_required", st)
  defp frame(t, f, st), do: live(t, f, st)

  defp live("ping", _, st), do: {:push, txt(%{"t" => "pong"}), st}

  defp live("evs", %{"items" => items}, st) when is_list(items) do
    # The writer commits the batch in its own time and pushes the ack here; this loop stays free
    # for tool_req / tool_res / ping frames instead of queueing them behind a slow commit.
    Core.events_async(st.edge, items, self(), st.core)
    {:ok, st}
  end

  # live coalesced text delta of an Elixir-hosted session (never stored)
  defp live("stream", %{"sid" => sid, "topic" => topic, "ev" => ev}, st)
       when is_binary(sid) and is_binary(topic) and is_map(ev) do
    Polianka.EdgeLink.Native.relay_delta(sid, topic, ev)
    {:ok, st}
  end

  defp live("check", f, st) do
    case Core.check(st.edge, f, st.core) do
      %{} = r -> {:push, txt(r), st}
      _ -> {:ok, st}
    end
  end

  defp live("tool_req", %{"req_id" => id} = f, st) when is_binary(id) do
    Core.tool_req(st.edge, f, self(), Map.get(st.opts, :tool_opts, []))
    {:ok, st}
  end

  defp live("blob", f, st) do
    Core.blob_reply(st.edge, f, st.core)
    {:ok, st}
  end

  defp live(_, _, st), do: close(4000, "bad_frame", st)

  defp register(edge, f, st) do
    case Core.register(edge, self(), st.core, Map.take(f, ["host_id", "blob_dir"])) do
      {:ok, %{ack: a, policy: p, cmds: cmds} = ok} ->
        Process.send_after(self(), :idle_check, opt(st, :idle_ms, 30_000))
        w = %{"t" => "welcome", "ack" => a, "policy" => p, "grants" => ok[:grants], "proto" => f["proto"]}

        {:push, [txt(w) | Enum.map(cmds, &txt/1)], Map.merge(st, %{edge: edge, proto: f["proto"]})}

      _ ->
        close(1011, "core_unavailable", st)
    end
  end

  @impl WebSock
  def handle_info({:edge_push, f}, st), do: {:push, txt(f), st}
  def handle_info(:superseded, st), do: close(4001, "superseded", st)
  def handle_info(:hello_timeout, %{edge: nil} = st), do: close(1001, "hello_timeout", st)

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

  defp txt(f), do: {:text, JSON.encode!(f)}
  defp close(code, reason, st), do: {:stop, :normal, {code, reason}, st}
  defp now, do: System.monotonic_time(:millisecond)
end
