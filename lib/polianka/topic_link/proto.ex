defmodule Polianka.TopicLink.Proto do
  @moduledoc """
  The frames between a topic node (`Polianka.TopicNode.Link`) and the hub (`/ws/topic`, B4). One JSON object per
  WebSocket text message, the frame type in `"t"`.

      node -> hub   hello, events, status, cmd_result, topic_register, blob_get, appended, live, blob_put
      hub  -> node  welcome, nack, ack, cmds, catalog, blob, append

  `proto_version/0` rides in `hello`. The hub supports its own version and the one before (`supported?/1`), so a
  node one release behind still links; a node further behind gets `nack` reason `proto` ("update: rerun pjcode").

  `hello` carries what the hub needs to decide ownership and resume: `topic home mode node_epoch window_epoch
  schema_version head_seq acked_seq catalog_version inbox_seen release`. `mode` is `normal` or `smoke`; in smoke
  mode the hub sends no commands and the node applies nothing (failure-audit W2/W3).

  `append` (hub -> node, capability `append` in the hello's `caps`) is how the hub writes into a topic the node owns:
  the hub never gives a seq to an event of such a topic, the node appends the events (idempotent by id) and answers
  `appended` with their seqs; the events come back through `events` like any other. A `welcome` may arrive again
  while linked (`resync`): the hub repaired its copy and `acked_seq` is where the node resumes.

  `live` (node -> hub, only when the `welcome` says `"live" => true`, an older hub would close the link on it) carries
  the in-flight text and tool events of a session, `sid` and `ev` (the `{:stream, sid, ev}` shape the session page
  reads). It is never stored, never acked and may be dropped: the stored events are the truth.

  `blob_put` (node -> hub, only when the `welcome` says `"blobs" => true`) hands the hub a blob a node session
  attached (`hub_post` figures), `id` `"blob:" <> sha256`, bytes base64 in `data`. The node keeps the blob in its own
  store and queues the frame in its outbox, so a blob attached while the link is down reaches the hub on reconnect;
  the hub acknowledges the id once the blob is kept (or can never be: bad data).

  Frames the node must not lose (`cmd_result`, `topic_register`) carry an `id`; the hub acknowledges them with
  `ack` `ids`, events with `ack` `upto_seq`.
  """

  @proto 1

  @nack_reasons ~w(not_home proto stale_owner unsupported)
  @modes ~w(normal smoke)

  @required %{
    "hello" => ~w(proto mode topic home node_epoch window_epoch schema_version head_seq acked_seq release),
    "welcome" => ~w(proto topic),
    "nack" => ~w(reason),
    "events" => ~w(topic from_seq events),
    "ack" => [],
    "status" => ~w(topic),
    "cmds" => ~w(cmds),
    "cmd_result" => ~w(id cmd_id status),
    "catalog" => ~w(version),
    "blob_get" => ~w(sha256),
    "blob" => ~w(sha256),
    "topic_register" => ~w(id topic home),
    "append" => ~w(id events),
    "appended" => ~w(id),
    "live" => ~w(sid ev),
    "blob_put" => ~w(id sha256),
    "ask" => ~w(id q),
    "answer" => ~w(id)
  }

  @doc "The protocol version this build speaks."
  @spec proto_version() :: pos_integer
  def proto_version, do: @proto

  @doc "Does a peer speaking `version` link with this build (N and N-1)?"
  @spec supported?(term) :: boolean
  def supported?(version) when is_integer(version), do: version in [@proto, @proto - 1] and version >= 1
  def supported?(_), do: false

  @doc "The frame types."
  def types, do: Map.keys(@required)

  @doc "Build a `hello`. Missing counters default to 0, `mode` to `normal`. An optional `token` is the hub credential."
  def hello(%{} = a) do
    frame(
      "hello",
      token(a[:token], %{
        "proto" => @proto,
        "mode" => to_string(a[:mode] || "normal"),
        "topic" => a.topic,
        "home" => a.home,
        "node_epoch" => a[:node_epoch] || 0,
        "window_epoch" => a[:window_epoch] || 0,
        "schema_version" => a[:schema_version] || 1,
        "head_seq" => a[:head_seq] || 0,
        "acked_seq" => a[:acked_seq] || 0,
        "catalog_version" => a[:catalog_version] || 0,
        "inbox_seen" => a[:inbox_seen] || 0,
        "release" => a[:release],
        "caps" => a[:caps] || []
      })
    )
  end

  defp token(nil, m), do: m
  defp token(t, m), do: Map.put(m, "token", t)

  def welcome(topic, extra \\ %{}), do: frame("welcome", Map.merge(%{"proto" => @proto, "topic" => topic}, extra))

  def nack(reason, text \\ nil) when reason in @nack_reasons,
    do: frame("nack", %{"reason" => reason, "text" => text || nack_text(reason)})

  def events(topic, from_seq, events),
    do: frame("events", %{"topic" => topic, "from_seq" => from_seq, "events" => events})

  @doc "Acknowledge events up to `upto_seq` and/or outbox frames by `ids`."
  def ack(upto_seq, ids \\ []), do: frame("ack", %{"upto_seq" => upto_seq, "ids" => ids})

  @doc """
  An `ack` with `gap`: the hub could not take a frame that starts past its replica, it holds events up to `upto_seq`
  and the node sends again from there. A node that predates it reads a plain `ack` (and ignores it, as before).
  """
  def gap(upto_seq), do: frame("ack", %{"upto_seq" => upto_seq, "ids" => [], "gap" => true})

  def status(topic, %{} = s), do: frame("status", Map.put(s, "topic", topic))

  def cmds(list), do: frame("cmds", %{"cmds" => list})

  def cmd_result(cmd_id, status, result \\ nil) when status in ~w(accepted delivered failed expired superseded),
    do: frame("cmd_result", %{"id" => "res:" <> cmd_id, "cmd_id" => cmd_id, "status" => status, "result" => result})

  def topic_register(topic, home, extra \\ %{}),
    do: frame("topic_register", Map.merge(%{"id" => "reg:" <> topic, "topic" => topic, "home" => home}, extra))

  def catalog(version, delta), do: frame("catalog", %{"version" => version, "delta" => delta})
  def blob_get(sha256), do: frame("blob_get", %{"sha256" => sha256})
  @doc "Hub -> node: append these events (string-keyed, ids set) to the topic the node owns."
  def append(id, events), do: frame("append", %{"id" => id, "events" => events})

  @doc "Node -> hub: the answer to `append`: `%{\"seqs\" => [...]}` or `%{\"error\" => text}`."
  def appended(id, %{} = result), do: frame("appended", Map.put(result, "id", id))

  @doc "Node -> hub: a live (never stored) text or tool event of session `sid`."
  def live(sid, %{} = ev), do: frame("live", %{"sid" => sid, "ev" => ev})

  @doc "Node -> hub: the blob `sha256` (the outbox keeps it without `data`; the link adds the bytes when it sends)."
  def blob_put(sha256), do: frame("blob_put", %{"id" => "blob:" <> sha256, "sha256" => sha256})

  def blob(sha256, data64), do: frame("blob", %{"sha256" => sha256, "data" => data64})

  @doc """
  A question to the other side (cap `ask`), answered by `answer` with the same `id`. Hub -> node: `copy_sum`,
  `copy_ids`, `copy_rows` (`Polianka.TopicLink.CopyCheck`); node -> hub: `records_since`, `records_see`
  (`Polianka.TopicLink.RecordsLink`).
  """
  def ask(id, q, args \\ %{}), do: frame("ask", %{"id" => id, "q" => q, "args" => args})

  @doc "The answer to `ask` `id`: `{:ok, map}` -> `result`, `{:error, reason}` -> `error` (text)."
  def answer(id, {:ok, %{} = result}), do: frame("answer", %{"id" => id, "result" => result})
  def answer(id, {:error, reason}), do: frame("answer", %{"id" => id, "error" => error_text(reason)})

  @doc "An `answer` frame as a result."
  def answer_result(%{"result" => %{} = r}), do: {:ok, r}
  def answer_result(%{"error" => e}), do: {:error, e}
  def answer_result(f), do: {:error, "bad answer: #{inspect(Map.drop(f, ["t"]))}"}

  defp error_text(r) when is_binary(r), do: r
  defp error_text(r), do: inspect(r)

  defp frame(type, fields), do: Map.put(fields, "t", type)

  defp nack_text("proto"), do: "update: rerun pjcode"
  defp nack_text("not_home"), do: "this topic is not owned by this node"
  defp nack_text("stale_owner"), do: "the hub has a newer owner for this topic"
  defp nack_text(_), do: "unsupported"

  @doc "Frame to wire text."
  @spec encode(map) :: binary
  def encode(%{"t" => _} = f), do: JSON.encode!(f)

  @doc "Wire text to a validated frame: `{:ok, frame}` or `{:error, reason}`."
  @spec decode(binary) :: {:ok, map} | {:error, term}
  def decode(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = f} -> validate(f)
      {:ok, _} -> {:error, :not_a_frame}
      {:error, _} -> {:error, :bad_json}
    end
  end

  @doc "Check type, required keys and the closed vocabularies (`mode`, nack `reason`)."
  @spec validate(map) :: {:ok, map} | {:error, term}
  def validate(%{"t" => t} = f) do
    case @required do
      %{^t => keys} ->
        case Enum.reject(keys, &Map.has_key?(f, &1)) do
          [] -> vocab(f)
          missing -> {:error, {:missing, t, missing}}
        end

      _ ->
        {:error, {:unknown_type, t}}
    end
  end

  def validate(_), do: {:error, :not_a_frame}

  defp vocab(%{"t" => "hello", "mode" => m}) when m not in @modes, do: {:error, {:bad_mode, m}}
  defp vocab(%{"t" => "nack", "reason" => r}) when r not in @nack_reasons, do: {:error, {:bad_reason, r}}
  defp vocab(f), do: {:ok, f}
end
