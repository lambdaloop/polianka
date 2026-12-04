defmodule Polianka.Migrate.RehearsalLive do
  @moduledoc false
  # A `Live` over COPIES: topics, heads and runtime rows come from the copies in `REHEARSAL_DIR`, every session row
  # is `complete` and has no run dir (set on the copy), so closing is a no-op and nothing can reach a real daemon.
  @behaviour Polianka.Migrate.Live

  alias Polianka.EdgeStore
  alias Polianka.EventStore.Reader
  alias Polianka.Topic.{Inventory, Owner}

  def put(cfg), do: :persistent_term.put(__MODULE__, cfg)
  defp cfg, do: :persistent_term.get(__MODULE__)

  @impl true
  def topics do
    {:ok, rows} = Reader.q(cfg().store, Reader.topics_sql(), [], 120_000)
    rows |> Enum.map(&hd/1) |> Enum.reject(&Inventory.system?/1) |> Enum.sort()
  end

  @impl true
  def sessions(_topic), do: []
  @impl true
  def run_dirs(_topic), do: []
  @impl true
  def attached?(_topic), do: false
  @impl true
  def close(_topic), do: :ok
  @impl true
  def attach_refused?(topic), do: not Owner.local?(topic)
  @impl true
  def head_seq(topic), do: Reader.last_seq(cfg().store, topic)
  @impl true
  def outbox_pending, do: 0
  @impl true
  def topic_meta(topic), do: Map.get(cfg().meta, topic, %{"slug" => topic, "cwd" => nil})
  @impl true
  def runtime_snapshot(dest), do: File.cp(cfg().runtime, dest)

  @impl true
  def restore_rows(_topic, rows) do
    db = EdgeStore.open(cfg().runtime)
    pairs = for r <- rows.sessions, do: {"s:" <> r["id"], r}
    :ok = EdgeStore.kv_put_many(db, pairs ++ rows.pairs)
    for {id, body} <- rows.applied, do: EdgeStore.applied_put(db, id, body)
    EdgeStore.close(db)
    :ok
  end
end

defmodule Polianka.Migrate.RehearsalTest do
  # B7: the whole window, every fault point and the rollback after use, on COPIES of the live data (never run in the
  # normal suite: tag :real_copy). Environment: REHEARSAL_DIR (core.copy.db, runtime.copy.db, blobs/), REHEARSAL_OUT
  # (table.md and the journal go here), optional REHEARSAL_RELEASE + REHEARSAL_NODE_BIN for real smoke boots,
  # REHEARSAL_CASES (comma list of case numbers), REHEARSAL_FIXTURE=1 to build a small copy in REHEARSAL_DIR.
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias Polianka.Config
  alias Polianka.EdgeStore
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Sql}
  alias Polianka.Migrate.{FakeLive, Preflight, RehearsalLive, Smoke, Window}
  alias Polianka.Projection
  alias Polianka.Projection.Portable
  alias Polianka.Topic.Export.Verify
  alias Polianka.Topic.{Inventory, Owner, Store}
  alias Polianka.TopicLink.Catalog

  @moduletag :real_copy
  @moduletag timeout: :infinity

  @fault_points [
    {"before:freeze", :rollback},
    {"after:freeze", :rollback},
    {"before:close", :rollback},
    {"after:close", :rollback},
    {"before:drain", :rollback},
    {"after:drain", :resume},
    {"before:export", :rollback},
    {"after:export", :resume},
    {"before:flip", :rollback},
    {"after:flip", :resume},
    {"before:smoke", :resume},
    {"after:smoke", :rollback},
    {"before:thaw", :resume}
  ]

  setup_all do
    dir = System.fetch_env!("REHEARSAL_DIR")
    out = System.fetch_env!("REHEARSAL_OUT")
    File.mkdir_p!(out)
    core = Path.join(dir, "core.copy.db")
    runtime = Path.join(dir, "runtime.copy.db")
    File.mkdir_p!(Path.join(dir, "blobs"))

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"rehearsal_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {EventStore, path: core, name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off, lock_wait: 60_000},
        id: name
      )
    )

    if System.get_env("REHEARSAL_FIXTURE") == "1" do
      %{runtime_db: rt} = FakeLive.hub_fixture(dir, name)
      File.cp!(rt, runtime)
    end

    meta = sanitize(runtime)
    RehearsalLive.put(%{store: name, runtime: runtime, meta: meta})
    topics = RehearsalLive.topics()
    FakeLive.flag(topics)

    # a rerun finds the symlink of the last run here: remove it first, `preflight_opts` writes a plain file there
    File.rm(Path.join([dir, "data", "core.db"]))
    pf = FakeLive.preflight_opts(dir)
    File.rm(Path.join(pf[:data_dir], "core.db"))
    File.ln_s!(core, Path.join(pf[:data_dir], "core.db"))
    pf = Keyword.delete(pf, :free_fun)

    release = System.get_env("REHEARSAL_RELEASE")
    bin = System.get_env("REHEARSAL_NODE_BIN")
    topics_dir = pf[:topics_dir]

    if release do
      System.put_env("POLIANKA_RELEASE", release)
      System.put_env("POLIANKA_NODE_HOST", "rehearsal")
    end

    node_fun = fn
      ["smoke", id] when is_binary(release) -> Smoke.node_cmd(%{node_bin: bin, topics_dir: topics_dir}, ["smoke", id])
      ["smoke", id] -> in_vm_smoke(topics_dir, id)
      ["stop", _] -> {:ok, "down"}
      ["status", _] -> {:error, {1, "down"}}
    end

    opts = [
      store: name,
      live: RehearsalLive,
      journal: [dir: Path.join(out, "migration"), echo: nil],
      preflight: pf,
      work_dir: Path.join(dir, "work"),
      blobs_dir: Path.join(dir, "blobs"),
      poll_ms: 100,
      ack_ms: 1_000,
      node_fun: node_fun,
      smoke_fun: fn id -> smoke_result(node_fun.(["smoke", id])) end
    ]

    File.write!(Path.join(out, "table.md"), "| case | result | ms | detail |\n|---|---|---|---|\n")

    on_exit(fn ->
      Owner.thaw_all()
      for t <- topics, do: Owner.unmark(t)
      FakeLive.unflag()
      Config.delete_test(:migration_fault)
      Config.delete_test(:migration_window_enabled)
    end)

    %{
      dir: dir,
      out: out,
      core: core,
      store: name,
      opts: opts,
      topics: topics,
      topics_dir: topics_dir,
      smoke_real?: is_binary(release)
    }
  end

  test "the window on copies", c do
    wanted = (System.get_env("REHEARSAL_CASES") || "1,2,3,4,5") |> String.split(",", trim: true)
    {:ok, failures} = Agent.start_link(fn -> 0 end)
    ctx = Map.put(c, :failures, failures)

    cases = [
      {"1", "preflight and the TUI check", &case_preflight/1},
      {"2", "clean window", &case_clean/1},
      {"3", "use of the nodes, then rollback after use", &case_use_and_rollback/1},
      {"4", "faults", &case_faults/1},
      {"5", "time budget", &case_budget/1}
    ]

    for {n, name, fun} <- cases, n in wanted, do: run_case(ctx, "#{n} #{name}", fun)
    File.write!(Path.join(c.out, "done"), "failures=#{Agent.get(failures, & &1)}\n")
    assert Agent.get(failures, & &1) == 0
  end

  # -- cases

  defp case_preflight(c) do
    res = Window.dry_run(c.opts)
    assert res.ok?, Enum.join(Preflight.lines(res), "; ")

    presence = Path.join([c.dir, "presence", "k"])
    File.mkdir_p!(presence)
    File.write!(Path.join(presence, "host.#{System.pid()}"), "")
    refute Window.dry_run(c.opts).ok?
    assert Window.dry_run(Keyword.update!(c.opts, :preflight, &Keyword.put(&1, :ignore_tuis, true))).ok?
    File.rm_rf!(presence)
    "#{length(res.topics)} topics clear; a live-looking TUI blocks, --ignore-tuis passes"
  end

  defp case_clean(c) do
    {:ok, inv} = Inventory.collect(c.core)
    user = Enum.reject(inv["topics"], &Inventory.system?(&1["topic"]))
    want = user |> Enum.map(& &1["events"]) |> Enum.sum()

    {us, res} = :timer.tc(fn -> Window.run(c.opts) end)
    assert {:ok, %{state: "done", topics: moved}} = res
    assert map_size(moved) == length(user)
    assert moved |> Map.values() |> Enum.map(& &1["events"]) |> Enum.sum() == want
    row = Catalog.window_get(c.store)
    secs = Map.new(row["phase_ms"], fn {k, v} -> {k, Float.round(v / 1000, 1)} end)
    mem(c, :clean_ms, div(us, 1000))

    "#{length(user)} topics, #{want} events, window #{Float.round(us / 1.0e6, 1)} s, phases (s) #{inspect(secs)}, #{smoke_kind(c)}"
  end

  defp case_use_and_rollback(c) do
    if Catalog.window_get(c.store)["state"] != "done", do: {:ok, _} = Window.run(c.opts)
    {:ok, inv} = Inventory.collect(c.core)
    sized = inv["topics"] |> Enum.reject(&Inventory.system?(&1["topic"])) |> Enum.sort_by(& &1["events"])
    t = hd(sized)["topic"]
    head = Reader.last_seq(c.store, t)
    others = for %{"topic" => o} <- Enum.take(sized, 4), o != t, do: {o, proj_hash(c.store, o)}

    sha = use_node(c, t, head)
    File.mkdir_p!(Path.join(c.topics_dir, "rehearsal-stray"))
    File.write!(Path.join([c.topics_dir, "rehearsal-stray", "topic.db"]), "x")

    {us, res} = :timer.tc(fn -> Window.rollback(c.opts) end)
    assert res == :ok
    check_rolled_back(c, t, head, sha, others)
    File.rm_rf!(Path.join(c.topics_dir, "rehearsal-stray"))
    cleanup_used(c)

    "rollback after use #{Float.round(us / 1.0e6, 1)} s; event+blob back on #{t}, stray topic listed, #{length(others)} untouched projections equal"
  end

  defp check_rolled_back(c, t, head, sha, others) do
    assert Reader.last_seq(c.store, t) == head + 1
    assert File.regular?(Polianka.Blobs.path(c.opts[:blobs_dir], sha))
    assert Enum.all?(Map.values(owners(c.store)), &(&1 == "live"))
    assert Owner.window() == nil
    for {o, h} <- others, do: assert(proj_hash(c.store, o) == h, "projection of #{o} changed")
  end

  defp case_faults(c) do
    first = hd(c.topics)
    rows = for {point, mode} <- @fault_points, do: {point, fault(c, point, mode)}
    rows = rows ++ [{"topic:export:" <> first, fail_topic(c, first)}]
    Enum.map_join(rows, "; ", fn {p, r} -> "#{p}: #{r}" end)
  end

  defp case_budget(c) do
    assert {:error, {:export_failed, fails}} = Window.run(Keyword.put(c.opts, :time_budget_ms, 1))
    assert Enum.all?(fails, &match?({_, :time_budget}, &1))
    reset!(c)
    "#{length(fails)} topics hit the budget, aborted before the flip, all live"
  end

  # -- faults

  defp fault(c, point, mode) do
    reset!(c)
    enable(point <> "=exit")
    caller = self()

    {_pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", [caller])
        Window.run(c.opts)
      end)

    receive do
      {:DOWN, ^ref, _, _, reason} -> assert reason == :fault, "killed with #{inspect(reason)}"
    end

    state = Catalog.window_get(c.store)["state"]
    assert Enum.uniq(Map.values(owners(c.store))) in [[], ["live"], ["topic_node"]], "mixed owners at #{point}"
    Config.put_test(:migration_fault, "")

    result =
      case mode do
        :resume ->
          assert {:ok, %{state: "done"}} = Window.resume(c.opts)
          "killed in #{state}, resumed to done"

        :rollback ->
          assert :ok = Window.rollback(c.opts)
          "killed in #{state}, rolled back"
      end

    reset!(c)
    result
  end

  defp fail_topic(c, topic) do
    reset!(c)
    enable("topic:export:#{topic}=fail")
    assert {:error, {:export_failed, [{^topic, {:fault, _}}]}} = Window.run(c.opts)
    assert Enum.all?(Map.values(owners(c.store)), &(&1 == "live"))
    refute File.exists?(Path.join(c.topics_dir, topic))
    Config.put_test(:migration_fault, "")
    reset!(c)
    "aborted, every new dir removed, all live"
  end

  # -- helpers

  defp run_case(c, name, fun) do
    t0 = System.monotonic_time(:millisecond)

    {ok?, detail} =
      try do
        {true, fun.(c)}
      rescue
        e -> {false, "FAILED: " <> String.slice(Exception.message(e), 0, 400)}
      catch
        kind, e -> {false, "FAILED: #{kind} #{inspect(e, limit: 5)}"}
      end

    unless ok?, do: Agent.update(c.failures, &(&1 + 1))
    ms = System.monotonic_time(:millisecond) - t0
    line = "| #{name} | #{if ok?, do: "ok", else: "FAILED"} | #{ms} | #{String.replace(detail, "|", "/")} |\n"
    File.write!(Path.join(c.out, "table.md"), line, [:append])
    IO.puts(line)
  end

  defp enable(fault) do
    Config.put_test(:migration_window_enabled, true)
    Config.put_test(:migration_fault, fault)
  end

  defp owners(store), do: store |> Catalog.all() |> Map.new(fn {t, r} -> {t, r["owner"]} end)

  # back to a clean live state between cases: roll back whatever is open, drop set-aside dirs (scratch only)
  defp reset!(c) do
    Config.put_test(:migration_fault, "")

    case Catalog.window_get(c.store) do
      %{"state" => s} when s in ~w(done rolling_back flipped smoke exporting preflight frozen closing draining) ->
        Window.rollback(c.opts)

      _ ->
        :ok
    end

    cleanup_used(c)
    assert Owner.window() == nil
    assert Enum.all?(Map.values(owners(c.store)), &(&1 == "live"))
  end

  defp cleanup_used(c), do: for(d <- Path.wildcard(Path.join(c.topics_dir, "*.used-*")), do: File.rm_rf!(d))

  # a node's work on one topic: one event, a blob, a runtime row
  defp use_node(c, t, head) do
    blob = "rehearsal blob #{System.unique_integer([:positive])}"
    sha = :crypto.hash(:sha256, blob) |> Base.encode16(case: :lower)
    path = Polianka.Blobs.path(Path.join([c.topics_dir, t, "blobs"]), sha)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, EventStore.zstd(blob))

    {:ok, db} = Sqlite3.open(Path.join([c.topics_dir, t, "topic.db"]))
    payload = JSON.encode!(%{"id" => "rehearsal", "blob" => "sha256:" <> sha})

    {:ok, _} =
      Sql.all(
        db,
        "INSERT INTO events (id, topic, seq, ts, received_at, type, class, origin, v, payload) VALUES (?1, ?2, ?3, ?4, ?4, 'post.created', 'fact', 'rehearsal', 1, ?5)",
        ["rehearsal-#{head + 1}", t, head + 1, "2026-12-04T00:00:00Z", payload]
      )

    Sqlite3.close(db)
    rdb = EdgeStore.open(Path.join([c.topics_dir, t, "runtime.db"]))
    :ok = EdgeStore.kv_put_many(rdb, [{"s:rehearsal-w", %{"topic" => t, "role" => "worker", "status" => "complete"}}])
    EdgeStore.close(rdb)
    sha
  end

  defp proj_hash(store, topic), do: store |> replay(topic, 0, Projection.new()) |> Projection.dump() |> Portable.hash()

  defp replay(store, topic, after_seq, st) do
    case EventStore.read(store, topic, after_seq, 250) do
      {:ok, [_ | _] = evs} ->
        replay(store, topic, List.last(evs)["seq"], Enum.reduce(evs, st, &Projection.apply(&2, &1)))

      _ ->
        st
    end
  end

  defp in_vm_smoke(topics, id) do
    {:ok, db} = Sqlite3.open(Path.join([topics, id, "topic.db"]), mode: :readonly)
    [[head]] = Verify.rows(db, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [id])
    Sqlite3.close(db)
    {:ok, JSON.encode!(%{"head_seq" => head, "schema_version" => Store.schema_version()})}
  end

  defp smoke_result({:ok, text}), do: {:ok, JSON.decode!(String.trim(text))}
  defp smoke_result(other), do: other

  defp smoke_kind(%{smoke_real?: true}), do: "smoke: real node boots"
  defp smoke_kind(_), do: "smoke: in-VM head check (no release given)"

  defp mem(c, k, v), do: File.write!(Path.join(c.out, "#{k}"), to_string(v))

  # every session row of the COPY becomes `complete` with no run dir; returns slug and folder per topic
  defp sanitize(runtime) do
    db = EdgeStore.open(runtime)

    try do
      ids = EdgeStore.kv_get(db, "session_index") || []
      rows = for id <- ids, is_map(r = EdgeStore.kv_get(db, "s:" <> id)), do: {id, r}
      safe = for {id, r} <- rows, do: {"s:" <> id, r |> Map.put("status", "complete") |> Map.put("run", nil)}
      if safe != [], do: :ok = EdgeStore.kv_put_many(db, safe)

      for {_, r} <- rows, r["role"] in ["manager", "root"], is_binary(r["topic"]), into: %{} do
        {r["topic"], %{"slug" => r["slug"] || r["name"] || r["topic"], "cwd" => r["cwd"]}}
      end
    after
      EdgeStore.close(db)
    end
  end
end
