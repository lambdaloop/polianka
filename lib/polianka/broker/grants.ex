defmodule Polianka.Broker.Grants do
  @moduledoc """
  Broker grants as hub events plus an edge-side projection.

  A topic24 approval becomes a `grant.changed` event (`op: created`, `GrantChangedPayload`),
  published to core (where `Polianka.Projection.Ledger.grant_changed/2` projects it into the
  `grants` table) and reduced here into the edge's own projection, which the broker reads on
  every request. Revocation is `grant.changed` `op: revoked` through the same path.

  The edge projection is a JSON file (`path/0`: `<data_dir>/broker_grants.json`), written
  atomically under a global lock. Broker grants are scoped to a topic (`scope.topic`), not to a
  session. Each projected grant also carries `id` and `fields` (the attrs), the shape
  `Polianka.Actions.Server` matches its own action grants against.
  """
  alias Polianka.Broker.Creds
  alias Polianka.Records.{Record, Store}

  require Logger

  @doc "Default projection file."
  def path do
    dir = Polianka.Config.get(:data_dir) || Path.join(System.tmp_dir!(), "polianka")
    Path.join(dir, "broker_grants.json")
  end

  @doc """
  Projection state: `%{grant_id => grant}`. A pattern stored with a credential in it (an old
  `https://git:TOKEN@host/id` row) is read as `https://host/id`; the next write stores it that way.
  """
  def load(path \\ path()) do
    path |> then(&Polianka.Persist.get(:broker_grants, &1)) |> sanitize()
  end

  @doc "The projection with credentials removed from every grant pattern (`Creds.strip/1`)."
  def sanitize(grants) when is_map(grants), do: Map.new(grants, fn {gid, g} -> {gid, clean_row(g)} end)
  def sanitize(other), do: other

  # every `pattern` at any depth (a row carries its pattern at the top, in `scope` and in a copy under `fields`)
  defp clean_row(%{} = g) do
    Map.new(g, fn
      {"pattern", p} when is_binary(p) -> {"pattern", Creds.strip(p)}
      {k, %{} = v} -> {k, clean_row(v)}
      kv -> kv
    end)
  end

  defp clean_row(other), do: other

  @doc """
  Rebuild the cache from core's `grants` rows (the authoritative store, filled from `grant.changed`).
  Rows keep their shape; only open broker-visible fields are carried. Returns the projection, or
  `{:error, reason}` when it could not be written.
  """
  def rebuild(rows, path \\ path()) when is_list(rows) do
    locked(path, fn ->
      store(path, project(rows))
    end)
  end

  @doc """
  Boot/restore from core's grant rows (the welcome snapshot). An empty or lost cache is rebuilt whole
  (`rebuild/2`). A live cache keeps what only the edge knows (a grant not yet published) and never
  reopens a grant the edge already revoked or expired (the revoke may still be in the outbox).
  """
  def restore(rows, path \\ path()) when is_list(rows) do
    # the empty-or-live decision is made under the lock, on the cache as it is when the lock is held:
    # a `record/2` landing between a read outside the lock and the write would be overwritten by a rebuild
    locked(path, fn ->
      case load(path) do
        local when local == %{} -> store(path, project(rows))
        local -> store(path, Map.merge(project(rows), local, &keep_closed/3))
      end
    end)
  end

  # `:global.trans/2` takes `{resource, requester}`: with the path as the requester every process asking for the
  # same file counts as the same requester and is granted the lock at once. The requester is the process,
  # so writers of one file really exclude each other (re-entrant within the process).
  # A bounded number of retries (never forever): if the lock cannot be had the work runs unlocked and says so,
  # since losing a grant is worse than a rare unserialized write.
  @lock_retries 200

  defp locked(path, fun) do
    case :global.trans({{__MODULE__, path}, self()}, fun, [node()], @lock_retries) do
      :aborted ->
        Logger.warning("broker grants: lock on #{path} not acquired, running unlocked")
        fun.()

      result ->
        result
    end
  end

  # a grant the edge already closed stays closed, an open one takes core's row
  defp keep_closed(_gid, core, %{"state" => "open"}), do: core
  defp keep_closed(_gid, _core, mine), do: mine

  # the projection on success, `{:error, reason}` when the row could not be written (the caller decides)
  defp store(path, g) do
    g = sanitize(g)

    case Polianka.Persist.put(:broker_grants, path, g) do
      :ok -> g
      {:error, _} = e -> e
    end
  end

  defp project(rows) do
    Enum.reduce(rows, %{}, fn r, acc ->
      gid = r["id"] || r["grant"]
      fields = Map.drop(r, ["id", "state"])
      p = Map.merge(fields, %{"op" => "created", "grant" => gid})
      acc |> then(&reduce(&1, p)) |> then(&reduce(&1, %{"op" => state_op(r["state"]), "grant" => gid}))
    end)
  end

  defp state_op("revoked"), do: "revoked"
  defp state_op("expired"), do: "expired"
  defp state_op(_), do: "noop"

  @doc "Reduce one `grant.changed` payload (or event with `payload`) into the projection."
  def reduce(grants, %{"payload" => %{} = p} = ev), do: reduce(grants, Map.put_new(p, "topic", ev["topic"]))

  def reduce(grants, %{"op" => "created", "grant" => gid} = p) do
    scope = p["scope"] || %{}

    Map.put(grants, gid, %{
      "grant" => gid,
      "id" => gid,
      "cls" => p["cls"] || p["class"],
      "scope" => scope,
      "fields" => Map.drop(p, ["op", "grant"]),
      "class" => p["class"] || p["d12_class"],
      "pattern" => scope["pattern"],
      "topic" => scope["topic"] || p["topic"],
      "session" => p["session"],
      "expires_at" => p["expires_at"],
      "ask" => p["ask"],
      "by" => p["by"],
      "state" => "open"
    })
  end

  def reduce(grants, %{"op" => op, "grant" => gid}) when op in ["revoked", "expired"] do
    case grants[gid] do
      nil -> grants
      g -> Map.put(grants, gid, Map.put(g, "state", op))
    end
  end

  def reduce(grants, _), do: grants

  @doc "Apply a `grant.changed` payload to the projection file; returns the new projection."
  def record(path \\ path(), payload) do
    locked(path, fn ->
      # a failed read must not turn into a one-grant projection written over the real one
      case Polianka.Persist.get_checked(:broker_grants, path) do
        {:ok, cur} -> store(path, reduce(cur, payload))
        {:error, _} = e -> e
      end
    end)
  end

  # Grants never expire: they last until revoked (an `expires_at` on an old row is shown, not enforced).
  @doc "Open grants as a list (the `Actions.Defaults.grants/0` shape)."
  def list(path \\ path()), do: load(path) |> Map.values() |> Enum.filter(&(&1["state"] == "open"))

  @doc """
  Open action grants (`topic_action`, legacy `project_action`) for `topic` in the
  `Polianka.Actions.Decl.grant_covers?/6` view `%{"id", "status", "source_by", "fields"}`
  (TS GrantView: `fields.role "grant"`, `source_by` from the creator). Topic-less grants
  match every topic, like a ledger policy without a topic scope.
  """
  def action_grants(topic, path \\ path()) do
    for g <- list(path),
        f = g["fields"] || %{},
        Polianka.Actions.Decl.action_grant_class?(f["d12_class"] || f["class"] || g["class"]),
        g["topic"] in [nil, topic] do
      %{
        "id" => g["id"] || g["grant"],
        "status" => nil,
        "source_by" => g["by"] || f["by"] || "human",
        "fields" =>
          f
          |> Map.put("role", "grant")
          |> Map.put("d12_class", f["d12_class"] || f["class"] || g["class"])
          |> session_nodes(g)
      }
    end
  end

  # "this session" grants cover the session that took the card and no other: bind them to its id
  defp session_nodes(%{"when" => "session"} = f, g),
    do: Map.update(f, "scope", %{"nodes" => List.wrap(g["session"])}, &Map.put(&1, "nodes", List.wrap(g["session"])))

  defp session_nodes(f, _g), do: f

  @doc "`grant.changed` created payload for a broker topic24 approval."
  def created_payload(attrs) do
    c = attrs["class"] || attrs["cls"]

    pattern = Creds.strip(attrs["pattern"])

    scope =
      Map.merge(
        attrs["scope"] || %{},
        Map.reject(%{"class" => c, "pattern" => pattern, "topic" => attrs["topic"]}, fn {_, v} -> v == nil end)
      )

    gid = attrs["grant"] || "gr_" <> (:crypto.strong_rand_bytes(8) |> Base.hex_encode32(case: :lower, padding: false))

    %{
      "op" => "created",
      "grant" => gid,
      "class" => c,
      "d12_class" => c,
      "cls" => attrs["cls"],
      "scope" => scope,
      "session" => attrs["session"],
      "ask" => attrs["ask"],
      "by" => attrs["by"] || "human",
      "via" => attrs["via"] || "card",
      "when" => attrs["when"],
      "expires_at" => attrs["expires_at"],
      "allows" => attrs["allows"] || attrs["note"]
    }
    |> Map.reject(fn {_, v} -> v == nil end)
  end

  @doc "`grant.changed` revoked payload."
  def revoked_payload(gid, via \\ "revoke"), do: %{"op" => "revoked", "grant" => gid, "via" => via}

  # ---- records path (spec c10 to c14, lane C): kind "grant" ----------------------------------------------------
  #
  # The hub (`Polianka.EdgeLink.GrantFold.sync/3`) writes one wanted `grant` record per standing grant of a topic
  # owned by the machine that hosts the topic. That machine's runner
  # (`Polianka.Broker.Grants.Reconciler`) applies it to this projection file; the records stay in the machine's
  # durable store, so a lost or unwritable file is re-applied on the next pass (issue #11) and readers that go
  # through `applied/2` read the latest pulled version at call time (GrantAppliedByNextCall), not the launch copy.

  @kind "grant"

  @doc "The record kind."
  def kind, do: @kind

  @doc """
  The wanted-record data for a projection row (kinds.ex grant shape: class, pattern, sid, via, why, state) plus
  `fields` (the row's attrs, so the machine rebuilds the identical row). `mode` is always "new": a machine still on
  an older release reads it to apply the record rather than leave the file to the old path.
  """
  def record_data(row) when is_map(row) do
    f = row["fields"] || %{}

    %{
      "class" => row["class"] || row["cls"],
      "pattern" => row["pattern"],
      "sid" => row["session"],
      "via" => f["via"],
      "why" => f["allows"],
      "state" => record_state(row["state"]),
      "fields" => f,
      "mode" => "new"
    }
    |> Map.reject(fn {_, v} -> v == nil end)
  end

  @doc "Record state of a projection row state: `open` (or unknown) is `active`, `revoked`/`expired` stay."
  def record_state("open"), do: "active"
  def record_state(s) when s in ["revoked", "expired"], do: s
  def record_state(_), do: "active"

  @doc "`row/1` that never raises: `{:ok, row}` or `{:error, reason}` for a malformed record."
  def safe_row(w) do
    {:ok, row(w)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "The projection row a wanted `grant` record stands for (the same row `reduce/2` builds from the event)."
  def row(%Record{id: gid, topic: topic} = w) do
    d = w.data || %{}
    p = (d["fields"] || %{}) |> Map.merge(%{"op" => "created", "grant" => gid})
    p = if topic, do: Map.put_new(p, "topic", topic), else: p
    g = Map.fetch!(reduce(%{}, p), gid)

    cond do
      Record.ending?(w) -> Map.put(g, "state", "revoked")
      d["state"] in ["revoked", "expired"] -> Map.put(g, "state", d["state"])
      true -> g
    end
  end

  @doc "Compare key of a row (what must match between the old projection and the records path)."
  def row_key(nil), do: nil

  def row_key(g) when is_map(g) do
    g
    |> Map.take(~w(id class cls pattern topic session state fields))
    # the hub's fold adds the event's topic and sid to the attrs, the edge's own write does not
    # (sid repeats the top-level "session", which is compared)
    |> Map.update("fields", %{}, &Map.drop(&1 || %{}, ["topic", "sid"]))
  end

  @doc """
  The open grants that apply to `topic` (topic-less ones included), read now. `opts`: `:path` (projection file),
  `:store` (this machine's records store, default `Polianka.EventStore`).

  When the local store holds grant records for the topic they decide its grants (topic-less grants stay on the
  file); with none the projection file answers alone.
  """
  def applied(topic, opts \\ []) when is_binary(topic) do
    # by construction: every call reads the machine's wanted grant records now, so a revoked grant stops the
    # next call (NoWriteOutsideGrant), a new one holds from it (GrantAppliedByNextCall) and a grant still wanted
    # never drops out between versions (GrantNoLapse); a lost projection file changes nothing here
    Polianka.Records.Monitors.watch(["GrantNoLapse", "NoWriteOutsideGrant", "GrantAppliedByNextCall"])
    path = opts[:path] || path()
    file = for g <- list(path), g["topic"] in [nil, topic], do: g

    case local_records(opts, topic) do
      [] -> file
      recs -> Enum.reject(file, &(&1["topic"] == topic)) ++ open_rows(recs)
    end
  end

  # a malformed record is skipped (logged once per id and version), never crashes the caller
  defp open_rows(recs) do
    for w <- recs, g = good_row(w), g != nil, g["state"] == "open", do: g
  end

  defp good_row(w) do
    case safe_row(w) do
      {:ok, g} ->
        g

      {:error, e} ->
        key = {__MODULE__, :bad_record, w.id, w.version}

        if :persistent_term.get(key, false) == false do
          :persistent_term.put(key, true)
          Logger.warning("grants: skipping malformed grant record #{w.id} v#{w.version}: #{e}")
        end

        nil
    end
  end

  @doc """
  The records store `applied/2` reads by default: this machine's store once the machine agent registered it with
  `put_records_store/1` (lane A), else `Polianka.EventStore`.
  """
  def records_store, do: :persistent_term.get({__MODULE__, :records_store}, Polianka.EventStore)

  @doc "Register this machine's records store for `applied/2` (called by the machine agent at start)."
  def put_records_store(store), do: :persistent_term.put({__MODULE__, :records_store}, store)

  defp local_records(opts, topic) do
    store = Keyword.get_lazy(opts, :store, &records_store/0)
    Store.list(store, kind: @kind, half: "wanted", topic: topic)
  catch
    kind, reason -> Polianka.Safe.fallback(:grants_local_records, kind, reason, [])
  end

  @doc """
  Put one row into the projection file under the lock (the reconciler's apply step). A row the file already
  closed (revoked or expired) stays closed: a grant id is never reopened, and a local revoke may still be on its
  way to the hub. Returns `{:ok, row_written}` or `{:error, reason}`.
  """
  def put_row(path \\ path(), gid, row) do
    locked(path, fn ->
      case Polianka.Persist.get_checked(:broker_grants, path) do
        {:ok, cur} ->
          cur = sanitize(cur || %{})

          row =
            case cur[gid] do
              %{"state" => s} = mine when s in ["revoked", "expired"] -> mine
              _ -> row
            end

          case store(path, Map.put(cur, gid, row)) do
            {:error, _} = e -> e
            _ -> {:ok, row}
          end

        {:error, _} = e ->
          e
      end
    end)
  end

  defmodule Reconciler do
    @moduledoc """
    Machine-side owner of `grant` records (`Polianka.Records.Runners` entry `:machine`). `fetch/2` reads the
    projection file row (the real world here). Every record is applied to the file. Seen data carries the applied
    `state`.
    `state` (from Runners) may be a map with `:path` (tests); nil means the default file.
    """
    use Polianka.Records.Reconciler

    alias Polianka.Broker.Grants

    @impl true
    def fetch({"grant", gid}, st) do
      case Polianka.Persist.get_checked(:broker_grants, path(st)) do
        {:ok, cur} -> {:ok, Map.get(Grants.sanitize(cur || %{}), gid)}
        {:error, e} -> {:error, "projection unreadable: " <> inspect(e)}
      end
    end

    @impl true
    def reconcile(%{wanted: nil}, _actual, _st), do: :unchanged
    def reconcile(_item, {:error, why}, _st), do: {:error, why}

    def reconcile(%{wanted: %Record{} = w}, {:ok, actual}, st) do
      case Grants.safe_row(w) do
        {:ok, want} -> decide(w, actual, want, st)
        {:error, e} -> {:error, "malformed grant record: " <> e}
      end
    end

    # an ending record (revoked at the hub) closes the file row, then answers gone
    defp decide(%Record{} = w, actual, want, st) do
      case {apply_row(st, w.id, actual, want), Record.ending?(w)} do
        {{:ok, _}, true} ->
          {:seen, "gone", "ended", %{}}

        # the seen state speaks the wanted record's words (`active`, not the file's `open`), so GrantWithinWanted
        # compares like with like
        {{:ok, g}, false} ->
          {:ok, "applied", %{"state" => Grants.record_state(g["state"])}}

        {{:error, e}, _} ->
          {:error, "apply failed: " <> inspect(e)}
      end
    end

    # a closed row is final (a grant id is never reopened); an equal row costs no write
    defp apply_row(st, gid, actual, want) do
      cond do
        is_map(actual) and actual["state"] in ["revoked", "expired"] -> {:ok, actual}
        Grants.row_key(actual) == Grants.row_key(want) -> {:ok, actual}
        true -> Grants.put_row(path(st), gid, want)
      end
    end

    defp path(%{path: p}) when is_binary(p), do: p
    defp path(_), do: Grants.path()
  end
end
