defmodule PoliankaWeb.ExtHttp.HostStore do
  @moduledoc """
  Writable host tokens and device pairings (TS hub `auth.add_host|revoke_host|check_host_token` and
  `pairing.py`). The imported hub.db stays read-only (`Polianka.Topic.HostAuth`); tokens minted by
  pairing and revocations live in `<data_dir>/ext_hosts.db` (same `hosts` / `pairings` columns as the
  TS migration). A row here for an alias overrides every hub.db token of that alias, so a rotated
  or revoked alias stops working everywhere.

  `check/2` is the auth for every host-token HTTP route; `HostAuth.check/2` should delegate here too
  (see the glue diff) so `/ws/ext` honours pairing and revoke.
  """
  alias Polianka.Topic.HostAuth

  @ttl_s 600
  @interval_s 2
  @start_per_min 5
  @max_pending 20
  @alphabet ~c"ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
  @code_re ~r/\A[A-Z2-9]{4}-[A-Z2-9]{4}\z/
  @alias_re ~r/\A[A-Za-z0-9._-]{1,40}\z/

  @schema """
  CREATE TABLE IF NOT EXISTS hosts (alias TEXT PRIMARY KEY, token_sha256 TEXT NOT NULL, hostname TEXT,
    created_at TEXT NOT NULL, revoked_at TEXT, last_seen_at TEXT);
  CREATE TABLE IF NOT EXISTS pairings (id TEXT PRIMARY KEY, code TEXT NOT NULL, poll_sha256 TEXT NOT NULL,
    host_alias TEXT NOT NULL, hostname TEXT, client_ip TEXT, user_agent TEXT,
    state TEXT NOT NULL DEFAULT 'pending', created_at TEXT NOT NULL, expires_at TEXT NOT NULL,
    decided_at TEXT, decided_via TEXT, claimed_at TEXT, replaced_token INTEGER NOT NULL DEFAULT 0);
  CREATE INDEX IF NOT EXISTS pairings_code ON pairings(code, state);
  """

  defmodule PairError do
    defexception [:code, status: 400, detail: ""]
    @impl true
    def message(e), do: e.code
  end

  def path do
    Polianka.Config.module_opts(__MODULE__)[:path] ||
      Path.join(Polianka.Config.get(:data_dir), "ext_hosts.db")
  end

  # ---------------------------------------------------------------- tokens

  @doc "Alias of a valid, non-revoked token (matching `alias` when given)."
  @spec check(String.t() | nil, String.t() | nil) :: {:ok, String.t()} | :error
  def check(token, alias \\ nil)

  def check(token, alias) when is_binary(token) and token != "" do
    h = sha(token)

    res =
      case q("SELECT alias, revoked_at FROM hosts WHERE token_sha256 = ?1", [h]) do
        {:ok, [[a, nil] | _]} -> {:ok, a}
        {:ok, [[_, _] | _]} -> :error
        _ -> legacy(token)
      end

    case res do
      {:ok, a} when alias == nil or a == alias -> {:ok, a}
      _ -> :error
    end
  end

  def check(_, _), do: :error

  # hub.db / config tokens, unless this store has a row for the alias (rotated or revoked here)
  defp legacy(token) do
    with {:ok, a} <- Map.fetch(HostAuth.hosts(), sha(token)),
         {:ok, []} <- q("SELECT 1 FROM hosts WHERE alias = ?1", [a]) do
      {:ok, a}
    else
      _ -> :error
    end
  end

  @spec add_host(String.t(), String.t() | nil) :: String.t()
  def add_host(alias, hostname \\ nil) do
    token = "plk_" <> (:crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false))

    {:ok, _} =
      q(
        "INSERT INTO hosts(alias, token_sha256, hostname, created_at) VALUES(?1, ?2, ?3, ?4) " <>
          "ON CONFLICT(alias) DO UPDATE SET token_sha256 = excluded.token_sha256, revoked_at = NULL, created_at = excluded.created_at",
        [alias, sha(token), hostname, now_iso()]
      )

    token
  end

  @doc "Revoke every token of `alias` (store and hub.db ones)."
  def revoke_host(alias) do
    {:ok, _} =
      q(
        "INSERT INTO hosts(alias, token_sha256, created_at, revoked_at) VALUES(?1, '', ?2, ?2) " <>
          "ON CONFLICT(alias) DO UPDATE SET revoked_at = COALESCE(hosts.revoked_at, excluded.revoked_at)",
        [alias, now_iso()]
      )

    true
  end

  defp alias_live?(alias) do
    case q("SELECT revoked_at FROM hosts WHERE alias = ?1", [alias]) do
      {:ok, [[nil]]} -> true
      {:ok, [_]} -> false
      _ -> alias in Map.values(HostAuth.hosts())
    end
  end

  # ---------------------------------------------------------------- pairing (pairing.py)

  @doc """
  Open a pairing request for `host_alias`. An alias that is already paired is refused (409 `alias_taken`)
  unless `replace: true`: approving it would replace that machine's token.
  """
  def start(host_alias, hostname, client_ip, user_agent \\ nil, opts \\ []) do
    alias = String.trim(host_alias || "")

    check_start!(alias, client_ip)
    check_alias_free!(alias, opts[:replace] == true)

    code = fresh_code()

    secret = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
    pid = "pr_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))
    t = System.os_time(:second)

    {:ok, _} =
      q(
        "INSERT INTO pairings(id, code, poll_sha256, host_alias, hostname, client_ip, user_agent, created_at, expires_at) " <>
          "VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)",
        [
          pid,
          code,
          sha(secret),
          alias,
          blank(String.slice(hostname || "", 0, 120)),
          client_ip,
          blank(String.slice(user_agent || "", 0, 200)),
          iso(t),
          iso(t + @ttl_s)
        ]
      )

    %{
      "pair_id" => pid,
      "poll_secret" => secret,
      "code" => code,
      "expires_at" => iso(t + @ttl_s),
      "interval_s" => @interval_s
    }
  end

  # raises PairError unless the alias is well formed and the pairing rate limits allow another request
  defp check_start!(alias, client_ip) do
    unless Regex.match?(@alias_re, alias),
      do: raise(PairError, code: "invalid_args", detail: "host_alias must be [A-Za-z0-9._-]{1,40}")

    unless rate_ok(client_ip || "?"),
      do:
        raise(PairError,
          code: "rate_limited",
          status: 429,
          detail: "at most #{@start_per_min} pairing requests per minute"
        )

    expire()

    {:ok, [[n]]} = q("SELECT COUNT(*) FROM pairings WHERE state = 'pending'", [])

    if n >= @max_pending,
      do: raise(PairError, code: "rate_limited", status: 429, detail: "too many pending pairing requests")
  end

  defp check_alias_free!(_alias, true), do: :ok

  defp check_alias_free!(alias, false) do
    if alias_live?(alias),
      do:
        raise(PairError,
          code: "alias_taken",
          status: 409,
          detail: "machine #{alias} is already paired: pick another alias, or pass replace to replace its token"
        )
  end

  # a free pairing code `ABCD-2345` (the last try is returned even if taken)
  defp fresh_code do
    Enum.reduce_while(1..10, nil, fn _, _ ->
      raw = for _ <- 1..8, into: "", do: <<Enum.random(@alphabet)>>
      c = String.slice(raw, 0, 4) <> "-" <> String.slice(raw, 4, 4)
      {:ok, rows} = q("SELECT 1 FROM pairings WHERE code = ?1 AND state IN ('pending','approved')", [c])
      if rows == [], do: {:halt, c}, else: {:cont, c}
    end)
  end

  def poll(pair_id, secret) do
    expire()

    r =
      case q("SELECT poll_sha256, state, host_alias, hostname, expires_at FROM pairings WHERE id = ?1", [pair_id || ""]) do
        {:ok, [row]} -> row
        _ -> nil
      end

    case r do
      [ph, st, alias, hostname, exp] when is_binary(secret) and secret != "" ->
        unless Plug.Crypto.secure_compare(ph, sha(secret)), do: not_found()
        poll_state(st, pair_id, alias, hostname, exp)

      _ ->
        not_found()
    end
  end

  defp poll_state("approved", pair_id, alias, hostname, _exp) do
    had = alias_live?(alias)

    # claim first, atomically: of two concurrent polls only the one whose UPDATE changed the row
    # mints the token, so the first token returned is never silently overwritten
    case q(
           "UPDATE pairings SET state = 'claimed', claimed_at = ?1, replaced_token = ?2 WHERE id = ?3 AND state = 'approved' RETURNING id",
           [now_iso(), if(had, do: 1, else: 0), pair_id]
         ) do
      {:ok, [_]} -> %{"state" => "claimed", "token" => add_host(alias, hostname), "host_alias" => alias}
      _ -> %{"state" => "claimed", "interval_s" => @interval_s}
    end
  end

  defp poll_state("pending" = st, _pair_id, _alias, _hostname, exp) do
    %{
      "state" => st,
      "interval_s" => @interval_s,
      "expires_in_s" => max(0, parse(exp) - System.os_time(:second))
    }
  end

  defp poll_state(st, _pair_id, _alias, _hostname, _exp), do: %{"state" => st, "interval_s" => @interval_s}

  defp not_found, do: raise(PairError, code: "not_found", status: 404, detail: "unknown pairing request")

  @doc "Approve or deny a pending code (TS `pairing.decide`; the `/pair` page or `host approve`)."
  def decide(code, approve, via) do
    expire()
    c = norm_code(code)
    unless Regex.match?(@code_re, c), do: raise(PairError, code: "invalid_args", detail: "code looks like ABCD-2345")

    case q("SELECT id FROM pairings WHERE code = ?1 AND state = 'pending' ORDER BY created_at DESC LIMIT 1", [c]) do
      {:ok, [[id]]} ->
        state = if approve, do: "approved", else: "denied"

        {:ok, _} =
          q("UPDATE pairings SET state = ?1, decided_at = ?2, decided_via = ?3 WHERE id = ?4", [
            state,
            now_iso(),
            via,
            id
          ])

        find(c)

      _ ->
        case q("SELECT state FROM pairings WHERE code = ?1 ORDER BY created_at DESC LIMIT 1", [c]) do
          {:ok, [[st]]} -> raise PairError, code: st, status: 409, detail: "pairing request is #{st}"
          _ -> raise PairError, code: "not_found", status: 404, detail: "no such pairing code"
        end
    end
  end

  @cols ~w(id code host_alias hostname client_ip state created_at expires_at decided_at decided_via claimed_at)
  def find(code) do
    expire()

    case q("SELECT #{Enum.join(@cols, ",")} FROM pairings WHERE code = ?1 ORDER BY created_at DESC LIMIT 1", [
           norm_code(code)
         ]) do
      {:ok, [row]} -> row_dict(row)
      _ -> nil
    end
  end

  def pending do
    expire()

    {:ok, rows} =
      q("SELECT #{Enum.join(@cols, ",")} FROM pairings WHERE state = 'pending' ORDER BY created_at DESC", [])

    Enum.map(rows, &row_dict/1)
  end

  defp row_dict(row) do
    m = Map.new(Enum.zip(@cols, row))
    Map.put(m, "alias_has_token", alias_live?(m["host_alias"]))
  end

  def norm_code(code) do
    c = String.replace(code || "", ~r/[^A-Za-z0-9]/, "") |> String.upcase()

    if String.length(c) == 8,
      do: String.slice(c, 0, 4) <> "-" <> String.slice(c, 4, 4),
      else: String.upcase(String.trim(code || ""))
  end

  defp expire,
    do:
      q("UPDATE pairings SET state = 'expired' WHERE state IN ('pending','approved') AND expires_at < ?1", [now_iso()])

  # Pairing starts per client key in a public duplicate_bag ETS table ({key, t}), owned by a supervised
  # Agent under Polianka.Aux that is started on first use (a fixed child id: racing first callers make one
  # owner). An unauthenticated request must not rewrite a global :persistent_term.
  @rl :polianka_pair_starts
  @rl_prune_over 1_000

  def reset_rate_limits, do: :ets.delete_all_objects(rl_table())

  defp rl_table do
    if :ets.whereis(@rl) == :undefined do
      spec = %{
        id: __MODULE__.RateTable,
        start:
          {Agent, :start_link,
           [fn -> :ets.new(@rl, [:named_table, :public, :duplicate_bag, write_concurrency: true]) end]}
      }

      Supervisor.start_child(Polianka.Aux, spec)
    end

    @rl
  end

  defp rate_ok(key) do
    t = System.monotonic_time(:millisecond)
    tab = rl_table()

    if :ets.info(tab, :size) > @rl_prune_over,
      do: :ets.select_delete(tab, [{{:_, :"$1"}, [{:<, :"$1", t - 60_000}], [true]}])

    recent = for {_, at} <- :ets.lookup(tab, key), t - at <= 60_000, do: at

    if length(recent) >= @start_per_min do
      false
    else
      :ets.insert(tab, {key, t})
      true
    end
  end

  # ---------------------------------------------------------------- sqlite

  defp q(sql, args) do
    p = path()
    File.mkdir_p!(Path.dirname(p))
    {:ok, db} = Exqlite.Sqlite3.open(p)

    try do
      :ok = Exqlite.Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")
      init(db, p)
      {:ok, st} = Exqlite.Sqlite3.prepare(db, sql)
      :ok = Exqlite.Sqlite3.bind(st, args)
      res = Exqlite.Sqlite3.fetch_all(db, st)
      Exqlite.Sqlite3.release(db, st)
      res
    after
      Exqlite.Sqlite3.close(db)
    end
  rescue
    e -> {:error, e}
  end

  defp init(db, p) do
    key = {__MODULE__, :init, p}

    unless :persistent_term.get(key, false) do
      :ok = Exqlite.Sqlite3.execute(db, @schema)
      :persistent_term.put(key, true)
    end
  end

  defp sha(s), do: :crypto.hash(:sha256, s) |> Base.encode16(case: :lower)
  defp blank(""), do: nil
  defp blank(s), do: s
  defp now_iso, do: iso(System.os_time(:second))
  defp iso(t), do: t |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defp parse(s) do
    case DateTime.from_iso8601(s || "") do
      {:ok, d, _} -> DateTime.to_unix(d)
      _ -> 0
    end
  end
end
