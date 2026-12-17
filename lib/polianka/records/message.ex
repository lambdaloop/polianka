defmodule Polianka.Records.Message do
  @moduledoc """
  Kind `message` (lane D1): a message to a topic's session (web/TUI prompt, steer, follow-up, abort, review result,
  delegate, intent resolve, hub send, contact parent) is a request record whose home is the topic.

  Accept = store (SEND_RECORD): a sender calls `send/6`, which writes the request with the sender's id (today's
  cmd id / idem key, so a resend is a no-op) and returns at once. Nothing waits on the node, so there is no "still
  running" refusal (NeverRefused); a sender keeps its draft only when the write itself fails (NotSentMeansNotSent).

  The topic node's owner (`node:<topic>`) moves it (reconciler, run by `Polianka.Records.Runner`):

      new -> accepted        it is in the topic log
      accepted -> running    taken: written before the session sees it (REQ_FIRST); waits behind older messages to the
                             same session (order), steer/abort never wait
      running                handed to the session (`hand`), re-handed after `rehand_ms` until the session claims it;
                             the session dedupes by cmd id (`Session.Server.Sends.claim_send`), so the model gets it at
                             most once (AtMostOnceToModel)
      -> done                only once the session's delivery event for the id exists (StatusTruthful)
      -> done (control)      a control op (abort, a read) at its one hand: it writes no delivery event, so it is never
                             re-handed (`"applied" => true`)
      -> failed              never taken: expired, or the session refused it (`reason` says why); a hand that could
                             not reach the session is retried

  Every recordable message to a node-owned topic goes this way (the `message` mode switch is retired): the old
  command path carries only other ops, and messages to a node whose `hello` lacks `records/1:message` (c13 rule 5).
  A record written by the retired `shadow` mode (`"shadow" => true`) is stepped like any other; the session's claim
  dedupes it against the old path's delivery by cmd id.

  State (Runner `:state`): `%{store: store}` plus optional `:hand` (`fn record -> {:ok, reply} | {:refused, why} |
  {:error, why}`; refused is final, error is retried), `:delivered?` (`fn record -> boolean | count | {:error, why}`), `:now`
  (`fn -> ms end`), `:rehand_ms` (30 000). The defaults hand through `Polianka.Edge.Runtime.handle/1` and read `input.delivered` from the topic store.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Record, Store}
  alias Polianka.TopicLink.{Forward, Inbox}

  @kind "message"
  @rehand_ms 30_000
  # ops that reach a busy session at once (D1 answer Q3): they never wait behind older messages
  @urgent ~w(steer abort)
  # a message handed this many times with no delivery event under its id is failed, not handed for ever
  @max_hands 20

  @doc "The record kind."
  def kind, do: @kind

  @doc "Owner identity of a topic's messages."
  def owner(topic), do: "node:" <> topic

  @doc """
  Store a message for `topic` as `writer` (a decider of `message`), id `id`. `data`: `"cmd"` (the command frame the
  session gets, as today), optional `"sid"`, `"op"` (rpc type), `"client_id"`, `"at"` (send order, set
  to now when absent), `"effect_key"` (G7, set to `message:<topic>:<id>` when absent: one delivery per key).
  Options: `:deadline_ms`.
  Returns `{:ok, record}` (also for a repeat of the same id by the same writer) or the store's error.
  """
  @spec send(Store.store(), String.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, Record.t()} | {:error, term()}
  def send(store, writer, topic, id, data, opts \\ []) when is_binary(topic) and is_binary(id) and is_map(data) do
    data =
      data |> Map.put_new("at", System.os_time(:millisecond)) |> Map.put_new("effect_key", "message:#{topic}:#{id}")

    fields = [topic: topic, owner: owner(topic), data: data, deadline_ms: opts[:deadline_ms], reason: "stored"]

    case Store.request(store, writer, @kind, id, fields) do
      {:ok, %Record{} = r} -> {:ok, r}
      {:ok, :unchanged} -> {:ok, Store.get(store, @kind, id, "request")}
      # the store names the failing op of a batch: `{index, reason}`
      {:error, {_index, why}} -> {:error, why}
      err -> err
    end
  end

  @doc """
  The record data for an old command frame `c` (as `Polianka.Topic.command/3` gets it): the frame itself plus the
  target session and rpc type, read the way `Polianka.Edge.Commands.Message` reads them.
  """
  @spec data_of_command(map()) :: map()
  def data_of_command(c) when is_map(c) do
    rpc = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || %{}
    args = if is_map(c["args"]), do: c["args"], else: %{}
    sid = c["session"] || c["sid"] || args["session"] || args["sid"]

    %{"cmd" => c, "op" => (is_map(rpc) && rpc["type"]) || "prompt", "sid" => sid}
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
    |> Map.new()
  end

  # rpc types that are not messages: model settings (lane B) and reads that answer with data the hub waits for (a
  # message record is handed to the session and its reply is dropped, so the hub would get a queued ack, not the list)
  @not_messages ~w(set_model set_thinking_level get_available_models)

  @doc "Is the command frame `c` a message the records path carries (rpc/send, not a model setting or a read: lane B)?"
  @spec recordable?(map()) :: boolean()
  def recordable?(%{"op" => op} = c) when op in ["rpc", "send"],
    do: data_of_command(c)["op"] not in @not_messages

  def recordable?(_c), do: false

  @doc """
  Route of command frame `c` for `topic`: `:records`, or `:old` for every non-message op.
  `caps` are the node's last `hello` caps (c13 rule 5: `:old` while the node cannot read `message` records; `:any`
  skips the check, for a node-side caller). With caps (hub side) the first `:records` route moves the open inbox
  messages over (`sync/3`).
  """
  def route(store, topic, c, caps \\ :any) do
    cond do
      not recordable?(c) -> :old
      caps == :any -> Forward.message_route(store, topic, :any)
      # hub side: a changed route first moves the open messages over (`sync/3`)
      true -> sync(store, topic, Forward.message_route(store, topic, caps))
    end
  end

  @doc """
  Hub side of the move to records for `topic` (c13 rule 2), run before routing a message and when the node links:
  on `:records` every open inbox message is stored as a record with its id (`Inbox.backfill/5`), once per hub run
  (a repeat adds nothing). Returns the route.
  """
  def sync(store, topic, route) do
    key = {__MODULE__, :synced, store, topic}

    if route == :records and :persistent_term.get(key, nil) != :records do
      with {:ok, _} <- Inbox.backfill(store, store, topic), do: :persistent_term.put(key, :records)
    end

    route
  rescue
    e ->
      require Logger
      Logger.error("topic #{topic}: message records sync to #{route} failed: #{Exception.message(e)}")
      route
  end

  @doc """
  Inbox items the hub pushes to `topic`'s node (old `cmds` frame): on route `:records` the messages that are stored as
  records are left out (the node's reconciler delivers them); otherwise all of them, unchanged.
  """
  def old_items(items, store, _topic, route) do
    if route == :records,
      do: Enum.reject(items, &(recordable?(&1["cmd"] || %{}) and Store.get(store, @kind, &1["id"], "request") != nil)),
      else: items
  end

  @doc """
  Store hub command frame `c` as message `key` for `topic` and give the sender's reply: `{:ok, %{"queued", "id",
  "status"}}` at once (NeverRefused) or `{:error, "not stored: ..."}`. The deadline is the old inbox expiry (`timeout`, at least 10 minutes).
  """
  def store_command(store, topic, key, c, timeout) do
    data = data_of_command(c)
    writer = if c["actor"] in [nil, "lili"], do: "lili", else: "hub"
    dl = System.os_time(:millisecond) + max(timeout, 600_000)

    case send(store, writer, topic, key, data, deadline_ms: dl) do
      {:ok, r} -> {:ok, %{"queued" => true, "id" => key, "status" => status(r)}}
      {:error, why} -> {:error, "not stored: #{inspect(why, limit: 5)}"}
    end
  end

  @doc "Page words for a record (PageSaysDelivered: `delivered` only when the state is `done`)."
  @spec status(Record.t() | nil) :: String.t()
  def status(nil), do: "unknown"
  def status(%Record{state: s}) when s in ["new", "accepted"], do: "queued"
  def status(%Record{state: "running"}), do: "sending"
  def status(%Record{state: "done"}), do: "delivered"
  def status(%Record{state: s}), do: s

  # ---- reconciler ----

  @impl true
  def fetch({@kind, id}, st) do
    store = store!(st)

    case Store.get(store, @kind, id, "request") do
      nil -> {:ok, :gone}
      r -> if look?(r), do: delivered(r, st), else: {:ok, :not_delivered}
    end
  end

  # the delivery events are read only where they can say something: a handed message, or a record of the retired
  # shadow mode (the old path may have delivered it)
  defp look?(%Record{state: "running"}), do: true
  defp look?(%Record{data: %{"shadow" => true}}), do: true
  defp look?(_r), do: false

  @impl true
  def reconcile(%Record{half: "request"} = r, actual, st), do: step(r, actual, st)

  # a pending answer writes nothing: the runner comes back after `pending_ms`
  @impl true
  def finish(%Record{half: "request"}, {:pending, _reason, _data}, _ctx), do: {:ok, :unchanged}
  def finish(item, result, ctx), do: Polianka.Records.Reconciler.write_result(item, result, ctx)

  # monitors (lane I) read `model_got`: how many delivery events the session wrote for the id
  defp got(n), do: %{"model_got" => n}

  defp step(_r, {:ok, {:delivered, n}}, _st), do: {:advance, "done", "delivered", got(n)}
  defp step(_r, {:ok, :gone}, _st), do: :unchanged
  defp step(_r, {:error, why}, _st), do: {:pending, "delivery not read: #{why}", %{}}

  defp step(%Record{state: "new"} = r, _actual, st) do
    if expired?(r, st),
      do: {:advance, "failed", "expired before it was taken"},
      else: {:advance, "accepted", "in the topic log"}
  end

  defp step(%Record{state: "accepted"} = r, _actual, st) do
    cond do
      expired?(r, st) -> {:advance, "failed", "expired before it was taken"}
      ahead = ahead_of(r, st) -> {:pending, "behind #{ahead}", %{}}
      true -> {:advance, "running", "taken"}
    end
  end

  defp step(%Record{state: "running", data: d} = r, _actual, st) do
    handed = d["handed_ms"]

    cond do
      # a control op (abort, a read) writes no delivery event: once handed it is applied, never handed again (a
      # re-hand of an old abort stopped turns every 30 s, live t_01M7XDFDD2KVA2AVE6Y65G7JGF 2026-12-08)
      control?(d) and is_integer(handed) ->
        {:advance, "done", "applied earlier", %{"applied" => true}}

      is_integer(handed) and now(st) - handed < Map.get(st, :rehand_ms, @rehand_ms) ->
        {:pending, "handed, waiting for the session", %{}}

      true ->
        hand(r, st)
    end
  end

  defp hand(%Record{data: d} = r, st) do
    hands = (d["hands"] || 0) + 1
    mark = %{"handed_ms" => now(st), "hands" => hands}
    control = control?(d)
    cap = max_hands(st)

    case hand_fun(st).(r) do
      # a control op is applied (or dropped by a session that is not running) at its one hand
      {:ok, _} when control ->
        {:advance, "done", "applied", Map.put(mark, "applied", true)}

      {:ok, %{"queued" => true} = reply} ->
        {:advance, "running", "waiting: #{reply["reason"] || "session not running"}", mark}

      # handed again and again, never confirmed: the loop guard (a hand that re-sends the text under another id
      # would otherwise start a new turn every `rehand_ms`)
      {:ok, _} when hands >= cap ->
        {:advance, "failed", "handed #{hands} times, the session never confirmed it"}

      {:ok, _} ->
        {:advance, "running", "handed to the session", mark}

      # the session said no (`accepted: false`): final, the page shows why
      {:refused, why} ->
        {:advance, "failed", "not delivered: #{text(why)}"}

      # could not reach the session (crash, timeout): try again after `rehand_ms`
      {:error, why} ->
        {:advance, "running", "hand failed, retrying: #{text(why)}", mark}
    end
  end

  # the oldest message to the same session, older than `r`, that is not handed yet (urgent ops never wait)
  defp ahead_of(%Record{data: d} = r, st) do
    if d["op"] in @urgent do
      nil
    else
      store!(st)
      |> Store.list(kind: @kind, half: "request", topic: r.topic, states: ["new", "accepted", "running"])
      |> Enum.filter(&(order(&1) < order(r) and &1.data["sid"] == d["sid"] and &1.data["op"] not in @urgent))
      |> Enum.reject(&(&1.state == "running" and is_integer(&1.data["handed_ms"])))
      |> Enum.min_by(&order/1, fn -> nil end)
      |> case do
        nil -> nil
        a -> a.id
      end
    end
  end

  # send order: the sender's clock when it stored the message (`seq` moves on every advance), then the id
  defp order(%Record{data: d, id: id}), do: {d["at"] || 0, id}

  defp delivered(r, st) do
    case delivered_fun(st).(r) do
      true -> {:ok, {:delivered, 1}}
      n when is_integer(n) and n > 0 -> {:ok, {:delivered, n}}
      f when f in [false, 0] -> {:ok, :not_delivered}
      {:error, why} -> {:error, text(why)}
    end
  end

  # ops the session confirms with an `input.delivered` event; any other op (abort, get_state, ...) is control
  @delivers ~w(prompt follow_up steer)
  # a record whose command is not a message at all (reopen_session, ...) is control whatever its `op` says: its
  # delivery event carries another id, so waiting for ours would re-hand it for ever
  defp control?(d), do: d["op"] not in @delivers or not message_cmd?(d["cmd"])

  defp message_cmd?(%{"op" => op}), do: op in ["rpc", "send"]
  defp message_cmd?(_), do: true

  defp max_hands(st), do: Map.get(st, :max_hands, @max_hands)

  defp expired?(%Record{deadline_ms: dl}, st), do: is_integer(dl) and dl < now(st)

  defp store!(%{store: s}), do: s
  defp store!(st), do: raise(ArgumentError, "#{inspect(__MODULE__)} needs state %{store: ...}, got #{inspect(st)}")

  defp now(st), do: (Map.get(st, :now) || fn -> System.os_time(:millisecond) end).()
  defp hand_fun(st), do: Map.get(st, :hand) || (&live_hand/1)
  defp delivered_fun(st), do: Map.get(st, :delivered?) || (&live_delivered?/1)

  defp text(why) when is_binary(why), do: why
  defp text(why), do: inspect(why, limit: 10)

  # ---- live adapters (topic node) ----

  @doc false
  # the command frame as the old path gives it to the node's edge runtime, with the record id as cmd id
  def command_of(%Record{id: id, topic: t, data: d}) do
    (d["cmd"] || %{})
    |> Map.merge(%{"id" => id, "cmd_id" => id, "topic" => t})
  end

  defp live_hand(r) do
    case Polianka.Edge.Runtime.handle(command_of(r)) do
      {:ok, _} = ok -> ok
      {:error, _} = e -> e
      %{"accepted" => false} = reply -> {:refused, reply["error"] || "refused"}
      reply when is_map(reply) -> {:ok, reply}
      other -> {:ok, other}
    end
  catch
    kind, why -> {:error, "#{kind}: #{inspect(why, limit: 5)}"}
  end

  @delivered_limit 2_000
  defp live_delivered?(%Record{id: id, topic: t}) do
    case Polianka.EventStore.Reader.of_type(Polianka.Topic.Store.name(t), t, "input.delivered", @delivered_limit, 2_000) do
      {:ok, evs} -> model_count(evs, id)
      other -> {:error, inspect(other, limit: 5)}
    end
  end

  @doc false
  # How many times the model got message `id` (its `model_got`), from the topic's `input.delivered` events. One
  # delivery writes up to two: the edge's hand-off mark when the session takes the input (how `sent`, `queued`,
  # `prompt`, `steer`, `held`, `starting`) and the daemon's `injected` when jcode puts it into a turn. Only `injected`
  # counts a model delivery; a hand-off mark alone counts as one (the session has it, jcode has not said so yet). A
  # resend under the same id (`id~2`) is a second `injected`. Across a reconnect, relaunch or node restart the
  # session's claim (`Session.Server.Sends.claim_send`, persisted `seen_cmds`) and the connect task's injected-ids
  # read (`Session.Server.Connect.delivered_cmds/1`) keep it at one; counting both marks reported 2 for a message
  # taken while its session was still connecting (live t_01M7XDFDD2KVA2AVE6Y65G7JGF 2026-12-08).
  def model_count(evs, id) do
    hows = for %{"payload" => p} <- evs, base_id(p["cmd_id"]) == id, do: p["how"]

    case Enum.count(hows, &(&1 == "injected")) do
      0 -> min(length(hows), 1)
      n -> n
    end
  end

  defp base_id(c) when is_binary(c), do: String.replace(c, ~r/~\d+$/, "")
  defp base_id(_), do: nil
end
