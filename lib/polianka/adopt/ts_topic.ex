defmodule Polianka.Adopt.TsTopic do
  @moduledoc """
  Read-only view of a topic the TS ext runs (the reference layout, see
  `ext/host/jcode-root.ts` and `ext/src/runtime/children.ts`):

    * root home: `<state>/jcode/<sha256(realpath(folder) <> "\\0" <> slug)[0:16]>`,
      `<state>` = `$POLIANKA_STATE_DIR` or `~/.local/state/polianka`; it holds
      `topic.json` `{entry: {topic_id, name, dir, root_session_id}, sid}`.
    * registry: `<folder>/dev/topics/<entry.dir || entry.name>/sessions.json`
      (`polianka.sessions/2`), one row per child: model (`provider/id`), thinking,
      access, status, harness, session_file, cwd (the worktree).
    * a jcode child's JCODE_HOME is `dirname(dirname(session_file))`, its jcode
      session id the file's basename; `<home>/active_pids/<jsid>` names the daemon
      that loaded it.
    * root lock: `<folder>/.pi/polianka/<topic_id>/root.lock` `{pid, host, gen, ...}`.
  """

  @doc "The TS state dir."
  def state_dir(env \\ System.get_env()) do
    case env["POLIANKA_STATE_DIR"] do
      d when is_binary(d) and d != "" -> d
      _ -> Path.join(System.user_home!(), ".local/state/polianka")
    end
  end

  @doc "The root's jcode home for a topic folder and slug (jcode-root.ts)."
  def root_home(folder, slug, state \\ state_dir()) do
    h = :crypto.hash(:sha256, [realpath(folder), 0, slug]) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    Path.join([state, "jcode", h])
  end

  @doc "J56 (jcode-root.ts:29): a topic slug, `[a-z0-9][a-z0-9-]{0,39}`."
  def valid_slug?(s), do: is_binary(s) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,39}\z/, s)

  @doc """
  J56 (jcode-root.ts:34-42): a topic folder without `.pi/hub.json` inherits the paired hub
  (`$POLIANKA_HUB_URL`, else `hub_url` of `<config>/config.json`). Returns `:exists`, `{:created, path}`
  or `{:error, :no_hub}`.
  """
  def ensure_hub_json(folder, env \\ System.get_env()) do
    p = Path.join([folder, ".pi", "hub.json"])
    if File.exists?(p) do
      :exists
    else
      cdir = case env["POLIANKA_CONFIG_DIR"] do
        d when is_binary(d) and d != "" -> Path.expand(d)
        _ -> Path.join(System.user_home!(), ".config/polianka")
      end
      user = case read_json(Path.join(cdir, "config.json")) do {:ok, %{} = m} -> m; _ -> %{} end
      case env["POLIANKA_HUB_URL"] || user["hub_url"] do
        url when is_binary(url) and url != "" ->
          File.mkdir_p!(Path.dirname(p))
          j = %{"hub_url" => url} |> then(&if(is_binary(user["host_alias"]), do: Map.put(&1, "host_alias", user["host_alias"]), else: &1))
          tmp = p <> ".tmp-#{System.unique_integer([:positive])}"
          File.write!(tmp, JSON.encode!(j))
          File.rename!(tmp, p)
          {:created, p}
        _ -> {:error, :no_hub}
      end
    end
  end

  @doc "`topic.json` of a root home."
  def topic_json(home), do: read_json(Path.join(home, "topic.json"))

  def registry_path(folder, entry), do: Path.join([folder, "dev", "topics", entry["dir"] || entry["name"], "sessions.json"])
  def lock_path(folder, topic_id), do: Path.join([folder, ".pi", "polianka", topic_id, "root.lock"])

  @doc """
  Everything about a topic: `{:ok, %{folder, slug, home, entry, root_jsid, lock, sessions}}`.
  Each session: id name role parent status harness model thinking access cwd home jsid session_file daemon_pid.
  """
  def read(folder, slug, opts \\ []) do
    folder = realpath(folder)
    home = opts[:root_home] || root_home(folder, slug, opts[:state_dir] || state_dir())
    with {:ok, tj} <- topic_json(home),
         %{"topic_id" => tid} = entry <- tj["entry"] || {:error, :no_entry} do
      reg = case read_json(registry_path(folder, entry)) do {:ok, r} -> r; _ -> %{"sessions" => []} end
      lock = case read_json(lock_path(folder, tid)) do {:ok, l} -> l; _ -> nil end
      {:ok, %{folder: folder, slug: slug, home: home, entry: entry, root_jsid: tj["sid"], lock: lock,
              root_pid: live_pid(lock && lock["pid"]),
              rows: reg["sessions"] || [], root_session: reg["root_session"] || entry["root_session_id"],
              sessions: Enum.map(reg["sessions"] || [], &session/1)}}
    end
  end

  @doc "One registry row with its jcode facts."
  def session(row) do
    sf = row["session_file"]
    {home, jsid} = if is_binary(sf), do: {Path.dirname(Path.dirname(sf)), Path.basename(sf, ".json")}, else: {nil, nil}
    %{id: row["id"], name: row["name"], role: row["role"], parent: row["parent"], mode: row["mode"],
      status: row["status"], status_reason: row["status_reason"], harness: row["harness"] || row["kind"],
      model: row["model"], thinking: row["thinking"], access: row["access"], cwd: row["cwd"], cost: row["cost_usd"],
      home: home, jsid: jsid, session_file: sf, daemon_pid: home && jsid && daemon_pid(home, jsid)}
  end

  @doc """
  The live daemon pid for `home`, else nil. `<home>/active_pids/<jsid>` holds
  the pid as the daemon saw it; inside a sandbox pid namespace that number
  names some unrelated host process, so a pid counts only when its environment
  carries `JCODE_HOME=<home>`. Otherwise /proc is searched for a jcode process
  with that home.
  """
  def daemon_pid(home, jsid) do
    case File.read(Path.join([home, "active_pids", jsid])) do
      {:ok, t} ->
        p = case Integer.parse(String.trim(t)) do {p, _} -> live_pid(p); _ -> nil end
        if p && home_of?(p, home), do: p, else: find_daemon(home)
      _ -> nil
    end
  end

  @doc false
  def home_of?(p, home) do
    case File.read("/proc/#{p}/environ") do
      {:ok, env} -> Enum.member?(String.split(env, <<0>>), "JCODE_HOME=" <> home)
      _ -> false
    end
  end

  @doc false
  def find_daemon(home) do
    case File.ls("/proc") do
      {:ok, ds} ->
        ds
        |> Enum.flat_map(fn d -> case Integer.parse(d) do {p, ""} -> [p]; _ -> [] end end)
        |> Enum.flat_map(fn p ->
          with true <- home_of?(p, home), {:ok, c} <- File.read("/proc/#{p}/cmdline"),
               argv = String.split(c, <<0>>, trim: true), true <- Enum.any?(argv, &String.contains?(&1, "jcode")) do
            [{p, argv}]
          else
            _ -> []
          end
        end)
        # the server (`jcode ... serve`) runs the tools; the api bridge's only child is the server
        |> Enum.sort_by(fn {_, argv} -> if "serve" in argv, do: 0, else: 1 end)
        |> Enum.map(&elem(&1, 0))
        |> List.first()
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def live_pid(p) when is_integer(p) and p > 0, do: if(File.exists?("/proc/#{p}"), do: p, else: nil)
  def live_pid(_), do: nil

  @doc """
  Rewrite registry rows (the hand-back marks them paused so the relaunched root
  resumes them on demand). Only call it while the TS root is down and our
  root.lock is held: the root is the registry's only other writer.
  `patches` is `%{id => patch}`; an id with no row is an error, nothing written.
  """
  def update_rows(folder, entry, patches) do
    path = registry_path(folder, entry)
    with {:ok, reg} <- read_json(path),
         rows = reg["sessions"] || [],
         [] <- Map.keys(patches) -- Enum.map(rows, & &1["id"]) do
      rows = Enum.map(rows, fn r -> Map.merge(r, patches[r["id"]] || %{}) end)
      tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
      with :ok <- File.write(tmp, JSON.encode!(Map.put(reg, "sessions", rows))), do: File.rename(tmp, path)
    else
      missing when is_list(missing) -> {:error, {:no_rows, missing}}
      e -> e
    end
  end

  @doc "Symlinks resolved per component, in-process (no external call); a missing tail stays as is."
  def realpath(p), do: resolve(Path.split(Path.expand(p)), "/", 0)

  defp resolve([], acc, _), do: acc
  defp resolve(_, acc, n) when n > 40, do: acc
  defp resolve(["/" | rest], _acc, n), do: resolve(rest, "/", n)
  defp resolve([c | rest], acc, n) do
    path = Path.join(acc, c)
    case :file.read_link_all(String.to_charlist(path)) do
      {:ok, l} -> resolve(Path.split(Path.expand(to_string(l), acc)) ++ rest, "/", n + 1)
      _ -> resolve(rest, path, n)
    end
  end

  def dev_dir(folder, entry), do: Path.join([folder, "dev", "topics", entry["dir"] || entry["name"]])

  @doc """
  Why each of `ids` is not between turns, from what the TS root persisted
  (children.ts / asks.ts / watches): `%{id => [reason]}`, only busy ones.
  Rows: status must be idle or paused (not access_pending), no
  `interrupted.mid_turn`, no `pending_inputs`, not `completing`. Asks: an open
  blocking ask, or an answered one not yet delivered. Watches: an armed watch
  owned by the session. Daemon: a live jcode daemon with child processes
  (an in-flight tool or bg job).
  """
  def busy(t, ids) do
    rows = Map.new(t.rows, &{&1["id"], &1})
    asks = asks(t.folder, t.entry)
    watches = watches(t.folder, t.entry)
    sess = Map.new(t.sessions, &{&1.id, &1})
    for id <- ids, why = busy_reasons(rows[id], sess[id], asks, watches, id), why != [], into: %{}, do: {id, why}
  end

  defp busy_reasons(nil, _, _, _, _), do: [:no_row]
  defp busy_reasons(r, s, asks, _watches, id) do
    # Watches move with the session (the edge restores them from the hub), idle ipython kernels
    # are restarted on demand, and an open action card is answered on the hub after the switch:
    # none of these is in-flight work, so none blocks a between-turns switch.
    mine = Enum.filter(asks, &(&1["session"] == id))
    open_blocking = Enum.filter(mine, &(&1["status"] == "open" and &1["blocking"]))
    stale_cards_only? = open_blocking != [] and Enum.all?(open_blocking, &action_card?/1)
    status_ok? = r["status"] in ~w(idle paused) or (r["status"] == "waiting_ask" and stale_cards_only?)
    kids = if s && s.daemon_pid, do: Enum.reject(proc_children(s.daemon_pid), &kernel?/1), else: []

    [
      not status_ok? && {:status, r["status"]},
      r["status_reason"] == "access_pending" && :access_pending,
      get_in(r, ["interrupted", "mid_turn"]) && :mid_turn,
      r["pending_inputs"] not in [nil, []] && :pending_inputs,
      r["completing"] && :completing,
      Enum.any?(mine, &((&1["status"] == "open" and &1["blocking"] and not action_card?(&1)) or (&1["status"] == "answered" and !&1["delivered_at"] and fresh_answer?(&1)))) && :ask,
      kids != [] && {:daemon_children, kids}
    ]
    |> Enum.filter(& &1)
  end

  @doc false
  def reasons(row, sess, asks, watches, id), do: busy_reasons(row, sess, asks, watches, id)

  # An answer that never got its "delivered" mark days ago (a broker run, an old TS restart)
  # is history, not work waiting for this turn: only recent ones hold a switch.
  @doc false
  def fresh_answer?(a, now \\ DateTime.utc_now()) do
    ans = if is_map(a["answer"]), do: a["answer"]["at"]
    case a["answered_at"] || ans do
      at when is_binary(at) ->
        case DateTime.from_iso8601(at) do
          {:ok, t, _} -> DateTime.diff(now, t) < 7_200
          _ -> true
        end
      _ -> true
    end
  end

  defp action_card?(a), do: a["irreversible_class"] == "action" or is_map(a["action_req"])

  @doc "An idle persistent kernel (ipython tool) under a session daemon, not a task."
  def kernel?(pid), do: Enum.any?(cmdline(pid), &String.contains?(&1, "ipykernel"))

  @doc "Fold `asks.jsonl` like `AskStore.load` (asks.ts)."
  def asks(folder, entry) do
    case File.read(Path.join(dev_dir(folder, entry), "asks.jsonl")) do
      {:ok, b} ->
        b |> String.split("\n", trim: true)
        |> Enum.reduce(%{}, fn line, m ->
          case JSON.decode(line) do
            {:ok, %{"op" => "open", "ask" => %{"id" => id} = a}} -> Map.put(m, id, a)
            {:ok, %{"op" => op, "ask" => id} = r} when is_binary(id) and is_map_key(m, id) -> Map.update!(m, id, &fold_ask(&1, op, r))
            _ -> m
          end
        end)
        |> Map.values()
      _ -> []
    end
  end

  defp fold_ask(a, "answer", r), do: Map.merge(a, %{"status" => "answered", "answer" => r["answer"], "answered_at" => r["at"]})
  defp fold_ask(a, "convert", r), do: Map.merge(a, %{"status" => "superseded", "delivered_at" => r["at"] || a["created_at"]})
  defp fold_ask(a, "delivered", r), do: Map.put(a, "delivered_at", r["at"])
  defp fold_ask(a, "withdraw", _), do: Map.merge(a, %{"status" => "open", "answer" => nil, "delivered_at" => nil})
  defp fold_ask(a, "cancel", r), do: Map.put(a, "status", if(r["reason"] == "superseded", do: "superseded", else: "cancelled"))
  defp fold_ask(a, _, _), do: a

  def watches(folder, entry) do
    case read_json(Path.join(dev_dir(folder, entry), "watches.json")) do
      {:ok, l} when is_list(l) -> l
      {:ok, %{"watches" => l}} when is_list(l) -> l
      {:ok, m} when is_map(m) -> Enum.filter(Map.values(m), &is_map/1)
      _ -> []
    end
  end

  @doc "Child pids of every thread of `pid` (/proc/<pid>/task/*/children)."
  def proc_children(pid) do
    case File.ls("/proc/#{pid}/task") do
      {:ok, tids} ->
        for tid <- tids, {:ok, b} <- [File.read("/proc/#{pid}/task/#{tid}/children")],
            c <- String.split(b), do: String.to_integer(c)
      _ -> []
    end
  end

  @doc "Process start time (clock ticks since boot, /proc/<pid>/stat field 22)."
  def start_time(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         [_, rest] <- String.split(stat, ") ", parts: 2),
         f when length(f) > 19 <- String.split(rest, " ") do
      {:ok, Enum.at(f, 19)}
    else
      _ -> :error
    end
  end

  def cmdline(pid) do
    case File.read("/proc/#{pid}/cmdline") do
      {:ok, b} -> String.split(b, <<0>>, trim: true)
      _ -> []
    end
  end

  # node's os.hostname() is uname nodename (may be the FQDN); :inet.gethostname truncates at the dot
  def hostname do
    case File.read("/proc/sys/kernel/hostname") do
      {:ok, h} when h != "" -> String.trim(h)
      _ -> {:ok, h} = :inet.gethostname(); to_string(h)
    end
  end

  def read_json(path) do
    with {:ok, b} <- File.read(path), {:ok, m} <- JSON.decode(b), do: {:ok, m}, else: (_ -> {:error, {:unreadable, path}})
  end
end
