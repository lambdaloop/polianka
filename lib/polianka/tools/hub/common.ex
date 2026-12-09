defmodule Polianka.Tools.Hub.Common do
  @moduledoc """
  Shared pure helpers for the hub tool builders: the per-request `ctx`, deterministic ids and
  events, reply shapes, and session-tree lookups.
  """

  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.{Inline, Lookup}

  @child_spawn_refused "hub_spawn is for the topic manager only. For parallel work use subagents: jcode's swarm or subagent tools (pi: its subagent tool), never hub sessions. For something only a new hub session can do (another mode, harness or access), ask your manager with contact_parent."

  @alphabet ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"

  @doc false
  def child_spawn_refused, do: @child_spawn_refused

  @doc false
  def ctx(frame, topic, proj) do
    req = frame["req_id"]
    sid = frame["session_id"]
    topic = frame["topic"] || topic || session_topic(proj, sid)

    %{
      req: req,
      key: slug(req),
      session: sid,
      topic: topic,
      cwd: frame["cwd"],
      edge: frame["edge"],
      ts: ulid_ts(req),
      proj: proj,
      # who started the turn and Lili's latest words (Polianka.Tools frame): hub_session D53, hub_delegate
      actor: frame["actor"],
      last_human: frame["last_human"],
      last_settled_at: frame["last_settled_at"],
      # set only by hub-internal callers (never from a session's tool args): this call is Lili's Start on a start card
      start_card: frame["start_card"] == true,
      # C3: the caller's available models (`[%{"provider", "id"}]`); nil = catalog unknown, the model passes through
      models: frame["models"]
    }
  end

  @doc false
  def session_topic(proj, sid), do: proj |> Db.get("sessions", sid) |> then(&(&1 && &1["topic"]))

  @doc false
  def slug(req), do: req |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")

  @doc "ISO timestamp from a ULID's 48-bit time; non-ULIDs get a fixed hash-derived epoch time."
  def ulid_ts(<<t::binary-size(10), _::binary-size(16)>> = req) do
    ms =
      t
      |> String.upcase()
      |> String.to_charlist()
      |> Enum.reduce_while(0, fn c, acc ->
        case Enum.find_index(@alphabet, &(&1 == c)) do
          nil -> {:halt, nil}
          i -> {:cont, acc * 32 + i}
        end
      end)

    if ms, do: iso(ms), else: hash_ts(req)
  end

  def ulid_ts(req), do: hash_ts(req)

  @doc false
  def hash_ts(req), do: iso(1_700_000_000_000 + :erlang.phash2(req, 1_000_000_000))

  @doc false
  def iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # id helpers: deterministic per (req_id, purpose)
  @doc false
  def oid(ctx, prefix), do: "#{prefix}_#{ctx.key}"

  @doc false
  def ev(ctx, n, type, payload, takeaway \\ nil) do
    %{
      "id" => "tq_#{ctx.key}_#{n}",
      "type" => type,
      "node" => ctx.session,
      "ts" => ctx.ts,
      "received_at" => ctx.ts,
      "class" => "agent",
      "origin" => "elixir",
      "takeaway" => takeaway && trunc(takeaway, 200),
      "payload" => payload
    }
  end

  @doc false
  def ok(events, text, details), do: {:ok, events, %{"text" => text, "details" => details}}

  @doc false
  def trunc(s, n) when is_binary(s), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)
  def trunc(s, n), do: trunc(to_string(s || ""), n)

  # the `why` of a ledger-bound request: any shape an agent sends reads as text, never raises
  @doc false
  def ledger_why(v) do
    case Polianka.Boundary.Ledger.parse_why(v) do
      {:ok, s} ->
        s

      {:error, why} ->
        Polianka.Boundary.rejected(:ledger_why, v, why)
        ""
    end
  end

  @doc false
  def blank?(s), do: not is_binary(s) or String.trim(s) == ""

  @doc false
  def no_arg?(v), do: v == nil or (is_binary(v) and String.trim(v) == "")

  @doc false
  def by(ctx), do: %{"kind" => "agent", "node" => ctx.session, "via" => "tool"}

  # the stored report doc of a `reports` row, read through the Report boundary parser (a doc it refuses
  # is counted and read as it is stored, so a malformed old doc never blocks a status or an update)
  @doc false
  def stored_doc(%{"report" => %{} = doc}) do
    case Polianka.Boundary.Report.parse(doc) do
      {:ok, r} -> Polianka.Boundary.Report.to_map(r)
      _ -> doc
    end
  end

  def stored_doc(_), do: nil

  @doc false
  def ancestor?(ctx, anc, sid, n \\ 0)
  def ancestor?(_ctx, _anc, nil, _), do: false
  def ancestor?(_ctx, _anc, _sid, n) when n > 20, do: false

  def ancestor?(ctx, anc, sid, n) do
    case Lookup.get(ctx, "sessions", sid)["parent"] do
      ^anc -> true
      p -> ancestor?(ctx, anc, p, n + 1)
    end
  end

  @doc false
  def attachment(a) when is_binary(a), do: %{"local_path" => a, "kind" => "file", "name" => Path.basename(a)}
  def attachment(%{} = a), do: Map.put_new(a, "kind", "file")
  def attachment(_), do: %{"kind" => "file"}

  # D41: the latest post takeaway rides on session.status
  @doc false
  def status_note(ctx, n, takeaway),
    do: ev(ctx, n, "session.status", %{"last_post_takeaway" => trunc(takeaway, 200), "last_post_at" => ctx.ts})

  @doc false
  def ledger_entry(ctx, id, a) do
    a
    |> Enum.reject(fn {_, v} -> v == nil end)
    |> Map.new()
    |> Map.merge(%{"id" => id, "ts" => ctx.ts, "by" => by(ctx), "status" => "active", "topic" => ctx.topic})
    |> Map.put_new("tags", [])
    |> Map.put_new("links", [])
  end

  @doc false
  def open_ask?(ctx, id), do: Lookup.get(ctx, "asks", id)["status"] == "open"

  # "manager" is the topic's root session and "parent" the caller's parent, as in TS
  @doc false
  def find_session(ctx, "manager") do
    root = Db.get(ctx.proj, "topics", ctx.topic)["root_session"]

    (root && Lookup.get(ctx, "sessions", root)) ||
      Db.first(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["name"] == "manager"))
  end

  def find_session(ctx, "parent") do
    case Lookup.get(ctx, "sessions", ctx.session)["parent"] do
      nil -> Db.first(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["name"] == "parent"))
      p -> Lookup.get(ctx, "sessions", p)
    end
  end

  def find_session(ctx, to) when is_binary(to) do
    Lookup.get(ctx, "sessions", to) ||
      Db.first(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["name"] == to)) ||
      old_name(ctx, to)
  end

  def find_session(_, _), do: nil

  # a renamed session keeps answering to its old names (they stay reserved in the topic)
  defp old_name(ctx, to) do
    case Db.first(ctx.proj, "session_names", &(&1["topic"] == ctx.topic and to in (&1["old_names"] || []))) do
      %{"sid" => sid} -> Lookup.get(ctx, "sessions", sid)
      _ -> nil
    end
  end

  @doc false
  def root?(ctx), do: Db.get(ctx.proj, "topics", ctx.topic)["root_session"] == ctx.session

  @doc false
  def descendant?(ctx, sid), do: root?(ctx) or descendant?(ctx, sid, 0)
  def descendant?(_ctx, nil, _), do: false
  def descendant?(_ctx, _, 20), do: false

  def descendant?(ctx, sid, n) do
    parent = Lookup.get(ctx, "sessions", sid)["parent"]
    parent == ctx.session or descendant?(ctx, parent, n + 1)
  end

  @doc false
  def filter_in(rows, _k, nil), do: rows
  def filter_in(rows, k, vals), do: Enum.filter(rows, &(&1[k] in List.wrap(vals)))

  @doc false
  def put_if(m, _k, nil), do: m
  def put_if(m, k, v), do: Map.put(m, k, v)

  @doc false
  def default("", d), do: d
  def default(s, _), do: s

  @doc false
  def strs(x), do: x |> List.wrap() |> Enum.filter(&(is_binary(&1) and String.trim(&1) != "")) |> Enum.uniq()

  @doc false
  def on(e, node), do: Map.put(e, "node", node)

  @doc false
  def node_name(ctx, sid), do: Lookup.get(ctx, "sessions", sid)["name"] || sid

  @doc false
  def descendants(ctx, sid) do
    Db.where(ctx.proj, "sessions", &(&1["topic"] == ctx.topic and &1["id"] != sid))
    |> Enum.filter(&ancestor?(ctx, sid, &1["id"]))
    |> Enum.sort_by(&{&1["depth"] || 0, &1["created_at"] || ""})
  end

  # the human's latest words (frame "last_human" %{"text", "at"}) asked for this op, and came after
  # Lili's own latest message; the agent's quote only counts in a turn Lili started herself
  @doc false
  def lili_words(ctx, agent_quote) do
    case ctx[:last_human] do
      %{"text" => t} when is_binary(t) -> t
      _ -> if ctx[:actor] == "human", do: agent_quote, else: ""
    end
  end

  # the last settled turn (frame "last_settled_at"), as TS lastHumanInput / lastSettledAt
  @doc false
  def human_asked?(ctx, re, opts \\ []) do
    case ctx[:last_human] do
      %{"text" => t} = h when is_binary(t) ->
        settled = ctx[:last_settled_at]
        at = h["at"]
        # epoch ms from Session.Server (numeric compare); ISO strings compare as text
        fresh =
          cond do
            is_integer(at) and is_integer(settled) -> at >= settled
            is_binary(at) and is_binary(settled) -> at >= settled
            true -> true
          end

        fresh and Regex.match?(re, if(opts[:negations], do: strip_negated(t, re), else: t))

      _ ->
        false
    end
  end

  @negation ~S"\b(?:not|never|no|without|unless|until|don'?t|doesn'?t|isn'?t|aren'?t|wasn'?t|shouldn'?t|can'?t|won'?t)"
  @filler ~S"(?:yet|really|quite|just|be|been|fully|actually|it|them|this|that|to)"

  # "don't complete it" / "not yet done" must not count as asking for it: drop the negated word
  @doc false
  def strip_negated(text, re) do
    neg = Regex.compile!(@negation <> "\\s+(?:" <> @filler <> "\\s+)*(?:" <> Regex.source(re) <> ")", "iu")
    Regex.replace(neg, text, " ")
  end

  @doc false
  def node_name_or_nil(_ctx, nil), do: nil
  def node_name_or_nil(ctx, sid), do: Lookup.get(ctx, "sessions", sid)["name"]

  @doc false
  def truthy?(v), do: v not in [nil, false, "", 0]

  @doc false
  def ms(iso) do
    case DateTime.from_iso8601(to_string(iso)) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> 0
    end
  end

  @doc false
  def num(v, _d) when is_number(v), do: v
  def num(_, d), do: d

  @doc false
  def trunc_h(h), do: round(h * 3_600_000)

  @doc false
  def fmt_h(h) when is_float(h), do: if(h == Float.round(h), do: trunc(h), else: h)
  def fmt_h(h), do: h

  @doc false
  def mode_or(m) when m in ["research", "build", "studio"], do: m
  def mode_or("exploration"), do: "research"
  def mode_or("experiment"), do: "research"
  def mode_or(nil), do: "research"
  def mode_or(m), do: to_string(m)

  # inline tables / markdown (root.ts:2373-2412) → attachments placed before the given ones
  @doc false
  def inline(a, ctx, stem, tool) do
    tables = Inline.tables(a)
    snips = Inline.markdown(a)
    blobs = [put_opts: [store: Inline.blob_store(ctx.topic)]]

    atts =
      Inline.table_attachments(tables, stem, blobs) ++ Inline.markdown_attachments(snips, stem, ctx.topic, blobs)

    tp = if tables == [], do: "", else: "\n\n" <> Enum.map_join(tables, "\n\n", &Inline.table_md/1)
    mp = Inline.markdown_preview(atts)
    {:ok, atts, tp <> if(mp == "", do: "", else: "\n\n" <> mp)}
  rescue
    e in ArgumentError -> {:error, "#{tool}: #{Exception.message(e)}"}
  end

  # The card may be a store event this topic has not folded yet (a foreign writer's append, no pubsub): the first
  # miss runs the catch-up off the host (EdgeIo.io) and the build runs again on the caught-up projection; a miss
  # after that is a real unknown ask.
  @doc false
  def find_ask(ctx, id) do
    case Db.get(ctx.proj, "asks", id) do
      nil ->
        Polianka.Tools.Hub.EdgeIo.io({:catch_up, id}, :error, fn -> Polianka.Topic.catch_up(ctx.topic) end)
        Db.get(ctx.proj, "asks", id) || {:error, "hub_approve: unknown ask #{id}"}

      ask ->
        ask
    end
  end
end
