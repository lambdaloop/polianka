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
end
