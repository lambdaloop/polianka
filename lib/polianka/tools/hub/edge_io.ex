defmodule Polianka.Tools.Hub.EdgeIo do
  @moduledoc """
  The hub tools' edge side: commands to a session's edge link, delivery to another session,
  and the attachment and report I/O that goes through it.
  """

  alias Polianka.Commands.Edge, as: EdgeQueue
  alias Polianka.EdgeLink.Core, as: EdgeCore
  alias Polianka.EdgeLink.Hub, as: EdgeHub
  alias Polianka.Tools.Hub.Lookup
  import Polianka.Tools.Hub.Common

  # a command to a host: one `command.created` on the host's command topic, then pushed
  @doc false
  def command(host, idem_key, cmd), do: edge_command(host, idem_key, cmd, 86_400_000)

  # A command to a host's edge link can take as long as its timeout (a spawn: minutes). It runs in
  # the io task, so the topic keeps serving other sessions meanwhile; a retry joins the wait.
  @doc false
  def edge_command(:node, idem_key, cmd, timeout), do: node_cmd(idem_key, cmd, timeout)

  def edge_command(host, idem_key, cmd, timeout) do
    io(
      {:edge_cmd, host, idem_key},
      {:error, "host #{host} did not answer the command"},
      fn -> EdgeQueue.enqueue(host, idem_key, cmd, timeout, edge_core(host)) end,
      timeout + 5_000
    )
  end

  # The link table is a call into the edge link; io keeps the handler free while it answers.
  @doc false
  def edge_list do
    io({:edge_list}, {:error, :link_unavailable}, fn -> EdgeHub.edges() end, 10_000)
  end

  # The home edge of a session: a call into the edge link, answered by the io task like edge_list.
  @doc false
  def edge_owner(sid) do
    io({:edge_owner, sid}, nil, fn -> EdgeHub.owner(sid) end, 10_000)
  end

  @doc false
  def deliver(ctx, sid, as, msg) do
    host = msg_host(ctx, sid)

    if host == nil do
      # no host connected: not delivered; the caller retries (DeliverRetry) instead of counting it as sent
      {:ok, :queued_no_host}
    else
      # actor "agent": a session's message is never Lili's input (no input.received, no naming relay)
      cmd = %{
        "op" => "rpc",
        "session" => sid,
        "topic" => ctx.topic,
        "actor" => "agent",
        "from" => ctx[:session_id] || ctx[:session],
        "cmd_id" => "msg:" <> ctx.key,
        "rpc" => %{"type" => as, "message" => msg}
      }

      # durable on core and delivered once; a message waits up to a day for an offline host
      case command(host, "msg:" <> ctx.key, cmd) do
        {:ok, _} -> {:ok, if(edge_up(host) == :ok, do: :delivered, else: :queued)}
        {:error, e} -> {:error, "could not deliver via host #{host}: #{inspect(e)}"}
        other -> {:error, "could not deliver via host #{host}: #{inspect(other)}"}
      end
    end
  end

  @doc false
  def msg_host(ctx, sid) do
    row = Lookup.get(ctx, "sessions", sid)

    cond do
      topic_node?() -> :node
      is_binary(row["host"]) and row["host"] != "" -> row["host"]
      not Polianka.Locality.local?(edge_core_name()) -> nil
      is_binary(o = edge_owner(sid)) -> o
      is_binary(ctx[:edge]) -> ctx[:edge]
      true -> nil
    end
  end

  @doc false
  # Slow file or cross-process work inside a build. Under `Polianka.Topic.Tools` the first call throws
  # and the topic runs `fun` in its own process, then runs the build again with the answer
  # (cached by `key`; `default` if the work crashed or timed out). Anywhere else it runs inline.
  def io(key, default, fun, timeout_ms \\ nil) do
    case Process.get(:pk_io) do
      nil ->
        fun.()

      %{^key => {:ok, v}} ->
        v

      %{^key => :error} ->
        default

      _ ->
        throw({:pk_io_needed, key, fun, timeout_ms})
    end
  end

  @doc false
  # Under `Polianka.Topic.Tools` a build that parked on `io` runs again with the work's answer and a fresh
  # projection that already shows the work's effect (an answered card): the id of the `{tag, id}` io this run
  # already did, else nil. A check before the io uses it to accept its own effect instead of refusing it.
  def io_done(tag) do
    case Process.get(:pk_io) do
      %{} = done -> Enum.find_value(Map.keys(done), &done_id(&1, tag))
      _ -> nil
    end
  end

  defp done_id({tag, id}, tag), do: id
  defp done_id(_key, _tag), do: nil

  # a figure attachment path (relative to the session cwd) → blob hex; nil keeps the path
  @doc false
  def upload_attachment(ctx, path) do
    full = if Path.type(path) == :absolute, do: path, else: Path.expand(path, ctx.cwd || File.cwd!())
    io({:upload, full}, nil, fn -> put_attachment(full, ctx) end)
  end

  @doc false
  def put_attachment(full, ctx \\ %{}) do
    with true <- Polianka.Tools.Attachments.readable?(full, ctx),
         {:ok, bytes} <- File.read(full),
         {:ok, sha} <- keep(bytes, MIME.from_path(full)) do
      sha
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # a topic node keeps the bytes in its own store and its link hands them to the hub; elsewhere the hub store
  defp keep(bytes, mime) do
    if Process.whereis(Polianka.TopicNode.Link),
      do: Polianka.TopicNode.Link.put_blob(Polianka.TopicNode.Link, bytes, mime: mime),
      else: Polianka.Blobs.put(bytes, store: Polianka.Config.get(:test_blob_store), mime: mime, origin: "report")
  end

  # explicit `host`, else the caller's own edge (frame edge, else the edge owning the session);
  # nil when there is no edge link (core-only), then the edge that reads the event launches it
  @doc false
  def spawn_host(a, ctx) do
    cond do
      is_binary(a["host"]) and a["host"] != "" ->
        a["host"]

      topic_node?() ->
        :node

      is_binary(ctx[:edge]) ->
        ctx[:edge]

      not Polianka.Locality.local?(edge_core_name()) ->
        nil

      true ->
        case edge_owner(ctx.session) do
          e when is_binary(e) -> e
          _ -> nil
        end
    end
  end

  @doc false
  def edge_up(:node), do: :ok

  def edge_up(host) do
    case edge_list() do
      %{^host => %{up: true}} -> :ok
      %{^host => %{up: false, since: t}} -> {:error, "host #{host} is offline since #{iso(t)}"}
      %{} -> {:error, "host #{host} is offline since never (no link from it yet)"}
      {:error, _} -> {:error, "host #{host} is offline since unknown (edge link unavailable)"}
    end
  end

  @doc false
  def edge_core(edge \\ nil), do: EdgeHub.core(edge)

  @doc false
  def edge_core_name do
    case edge_core() do
      a when is_atom(a) -> a
      _ -> EdgeCore
    end
  end

  # one edge command per session (idem_key per tool call + session); the first failure stops
  @doc false
  def edge_all(ctx, sessions, tag, cmd_fun) do
    Enum.reduce_while(sessions, :ok, fn s, :ok ->
      case edge_cmd(ctx, s["id"], "#{tag}:#{ctx.key}:#{s["id"]}", cmd_fun.(s)) do
        {:ok, _} -> {:cont, :ok}
        {:error, e} -> {:halt, {:error, "#{tag}: #{e}"}}
      end
    end)
  end

  # a durable edge command for the session's host; no edge link -> the event alone. edge_core(host):
  # the node's own edge is served by Local even while Core runs for remote edges (remote edges on).
  @doc false
  def edge_cmd(ctx, sid, idem_key, cmd), do: send_cmd(msg_host(ctx, sid), idem_key, cmd)

  defp send_cmd(nil, _idem_key, _cmd), do: {:ok, :recorded}

  defp send_cmd(:node, idem_key, cmd) do
    case node_cmd(idem_key, cmd, 60_000) do
      {:ok, _} -> {:ok, :node}
      {:error, e} -> {:error, "could not apply on this topic node: #{inspect(e)}"}
    end
  end

  defp send_cmd(host, idem_key, cmd) do
    case EdgeQueue.enqueue(host, idem_key, cmd, 86_400_000, edge_core(host)) do
      {:ok, _} -> {:ok, :sent}
      {:error, e} -> {:error, "could not reach host #{host}: #{inspect(e)}"}
      other -> {:error, "could not reach host #{host}: #{inspect(other)}"}
    end
  end

  # an explicit resume waits for the host's answer (its first start, bounded ~30 s on the edge): a start
  # failure comes back as "resume failed: <reason>", not as a resume that failed in the background
  # The wait itself runs after the tool's commands are pushed, outside the handler (see
  # Topic.Tools): here the resume is only registered as one to wait for.
  @doc false
  def resume_cmd(ctx, sid, idem_key, cmd) do
    host = msg_host(ctx, sid)

    case send_cmd(host, idem_key, cmd) do
      {:ok, :sent} = ok ->
        # the answer is awaited on the server that holds the command (Local for the node's own edge)
        Process.put(:pk_await, [{idem_key, edge_core(host)} | Process.get(:pk_await, [])])
        ok

      other ->
        other
    end
  end

  @doc false
  def resume_ack_ms, do: Polianka.Config.get(:resume_ack_ms)

  @doc "Waits for an edge command's answer: :ok, {:error, reason}, or :pending at the deadline."
  def await_ack(core, idem_key, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case EdgeQueue.await(idem_key, left, core) do
      {:ok, %{"status" => "applied", "result" => %{"accepted" => false} = r}} ->
        {:error, to_string(r["error"] || "resume failed")}

      {:ok, %{"status" => "applied"}} ->
        :ok

      {:ok, %{"status" => "failed", "result" => r}} ->
        {:error, to_string((is_map(r) && r["error"]) || "resume failed")}

      {:ok, %{"status" => "expired"}} ->
        {:error, "resume failed: the host did not answer"}

      # "unknown": the edge restarted while it applied the command; no answer will come, report it at the deadline
      {:ok, _} ->
        :pending

      {:error, :timeout} ->
        :pending
    end
  end

  # A topic node (role "topic") has no edge link: its sessions run under its own Edge.Runtime, so
  # hub commands (spawn, message, stop) go straight to that runtime, the same way the node's hub
  # link applies commands from the hub. `:node` stands for "this node" wherever a host goes.
  @doc false
  def topic_node?, do: "topic" in (Polianka.Config.get(:roles) || [])

  defp node_cmd(idem_key, cmd, timeout) do
    io(
      {:node_cmd, idem_key},
      {:error, "this topic node did not answer the command"},
      fn -> node_apply(Polianka.TopicNode.Link.with_cmd_id(cmd, idem_key)) end,
      timeout
    )
  end

  @doc false
  def node_apply(cmd) do
    apply_fun = Polianka.Config.get(:test_node_apply) || (&Polianka.Edge.Runtime.handle/1)

    case Polianka.Records.Requests.Gate.handle(cmd, apply_fun, topic: Polianka.TopicNode.Boot.config()[:id]) do
      %{"accepted" => false} = r -> {:error, r["error"] || "refused"}
      r -> {:ok, r}
    end
  catch
    :exit, e -> {:error, "runtime: #{inspect(e, limit: 5)}"}
  end
end
