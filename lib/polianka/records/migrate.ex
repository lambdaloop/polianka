defmodule Polianka.Records.Migrate do
  @moduledoc """
  The records migration from the hub (spec c13, lane M): flip a kind on a topic, see where every switch stands,
  read shadow reports, and roll back.

      Polianka.Records.Migrate.flip("watch", "t1", "shadow")
      Polianka.Records.Migrate.print_status()
      Polianka.Records.Migrate.rollback_all()

  From a shell: `scripts/records-flip.sh KIND TOPIC MODE`, `--status`, `--rollback [off]`
  (`scripts/rehearsal/rpc.sh` underneath).

  Where a switch is written (the store its reader looks in):

    * hub and topic kinds: the hub store. The node of a topic pulls its switch records over the topic link and
      writes their seen half back (`sync_switches/3`, run by `Polianka.Records.Link` on every tick, even while
      every kind of the topic is old, so the first flip arrives); a flip of a topic kind is done once that seen
      half reaches the hub. The node applies only `home: :topic` kinds: a hub kind runs on the hub, which reads its
      switch at use, so its seen half is written here at once and never by the node (rule 1: one writer per half).
      Under the rollback flag the link idles and switches do not sync, so a topic flip made during a rollback
      returns `{:error, {:not_caught_up, row}}` and is applied once the rollback is off.
    * machine kinds (`sandbox`, `task`): the machine agent's store (`Polianka.Machine.Agent.store/0`, so the flip
      runs on the machine node; pass `machine_store:` otherwise). Marked applied at once, like hub kinds.

  Shadow then new: `"new"` is refused unless the stored mode is `"shadow"` (or already `"new"`), and a flip to
  `"shadow"` resets that kind's shadow counters (here at the flip, on the node when it applies the switch), so the
  clean window is measured on the current shadow run only.

  Rollback: `rollback_all/1` sets `:records_rollback` (every kind on every topic reads `"old"`, the stored modes
  stay); `rollback_off/1` clears it and the stored modes apply again. A per-topic rollback is a flip back:
  `flip(kind, topic, "old")`, never refused. The flag goes through the user config file, so it reaches only the
  BEAMs that read that file (the hub and the nodes sharing its home directory, after their 5 s config poll); a node
  on a host with another home needs a per-topic flip back, or `rollback_all(layer: :runtime)` run on that node.

  Backfill (c13): a flip off `"old"` runs the kind's backfill on the owner side when the owning lane does not
  already run it on the mode change (`backfills/0` lists every kind). A failed backfill sets the switch back to the
  mode it had and the flip returns `{:error, {:backfill, reason}}`.

  Backup: a flip to `"new"` (from a mode other than new, not a machine kind) first takes a fresh verified copy of
  the topic's store (`backup_topic/2`); if it fails the flip is refused with `{:error, {:backup_failed, why}}` and
  nothing is written. `backup: false` skips it (`--no-backup` in the script).
  """

  require Logger

  alias Polianka.Records.{Kinds, Monitors, Record, Shadow, Store, Switch}
  alias Polianka.TopicLink.{Hub, RecordsLink}
  alias Polianka.TopicNode.Paths

  @writer "hub"
  @min_shadow_ms 3 * 3_600_000
  @wait_ms 60_000
  @poll_ms 200
  @reader "records_switch"

  # kind => {mod, fun} called as fun(hub_store) after the switch leaves "old" (the backfill reads the mode)
  @backfills %{"topic_home" => {Polianka.TopicLink.Catalog, :backfill}}

  @lane_backfills %{
    "message" => "Polianka.Records.Message.sync/3 (Inbox.backfill/5 on route change)",
    "wake" => "Polianka.Records.D2 flip backfill (old wake loop, wake_reconciler)",
    "watch" => "Polianka.Watches.Hub.RecordsLink.tick/1 adopts watches armed before the switch",
    "sandbox" => "Polianka.Machine.Backfill at machine agent start",
    "release" => "Polianka.Machine.Backfill at machine agent start"
  }

  # kinds with no backfill, and why (found in the lanes' modules at this build)
  @no_backfill %{
    "switch" => "the switch itself: no old state",
    "copy_check" => "planted by the checker for every linked topic on its first pass",
    "monitor" => "written by the monitor server on its next pass",
    "presence" => "rebuilt from live heartbeats: old presence is not carried",
    "task" => "jcode-owned requests start on the records path: no old tasks are carried",
    "topic_move" => "a move in flight finishes on the path it started on: none carried"
  }

  @doc """
  The backfill of every kind (`Polianka.Records.Kinds.names/0`): `{:migrate, {mod, fun}}` when a flip off old runs
  it here, `{:lane, where}` when the owning lane runs it itself, `{:none, why}` when none is wired: the kind's old
  state is not carried into records, so its records start from the flip on.
  """
  def backfills do
    wired =
      @backfills
      |> Map.new(fn {k, mf} -> {k, {:migrate, mf}} end)
      |> Map.merge(Map.new(@lane_backfills, fn {k, w} -> {k, {:lane, w}} end))

    for k <- Kinds.names(), into: %{} do
      {k, Map.get_lazy(wired, k, fn -> {:none, Map.get(@no_backfill, k, "no backfill wired by lane #{lane(k)}")} end)}
    end
  end

  defp lane(kind), do: (Kinds.get(kind) || %{})[:lane]

  # ---- flip ----

  @doc """
  Switch `kind` on `topic` to `mode` and wait until its owner runs it. Refused: an unknown kind or mode; a flip
  forward past a nonzero monitor (`Monitors.allow?/4`); a flip to `"new"` while the shadow compare is not clean
  for `min_shadow_ms`. Returns `{:ok, %{kind, topic, mode, version}}` or `{:error, reason}`, with
  `{:error, {:not_caught_up, row}}` when the owner has not answered within `wait_ms`.

  Options: `store` (hub store), `machine_store`, `writer` (`"hub"`), `monitors` (a monitor result),
  `min_shadow_ms` (3 h), `shadow` (`fn kind, topic -> report end`), `wait_ms` (60 s), `poll_ms`, `backfill`
  (default true), `backfills` (`%{kind => {mod, fun}}`, replaces the built-in table), `hub`
  (`Polianka.TopicLink.Hub` server), `backup` (default true; false; or `fn topic -> {:ok, path} | {:error, why} end`)
  plus the options of `backup_topic/2`. `monitors` may be a 0-arity fun; a monitor server that cannot be read
  refuses a flip forward with `{:error, {:monitors, :down}}`.
  """
  def flip(kind, topic, mode, opts \\ []) when is_binary(topic) do
    with {:ok, k} <- known(kind),
         :ok <- mode_ok(mode),
         {:ok, store} <- home_store(k, opts),
         before = Switch.stored_mode(store, kind, topic),
         :ok <- monitors_ok(kind, topic, mode, opts),
         :ok <- forward_ok(k, kind, topic, before, mode, opts),
         at = target(k, kind, topic, store, opts),
         :ok <- write(at, before, mode, opts) do
      wait(store, kind, topic, mode, deadline(opts), opts[:poll_ms] || @poll_ms)
    end
  end

  defp target(k, kind, topic, store, opts),
    do: %{k: k, kind: kind, topic: topic, store: store, writer: opts[:writer] || @writer}

  defp write(%{k: k, kind: kind, topic: topic, store: store, writer: writer} = at, before, mode, opts) do
    with {:ok, _} <- Switch.set(store, writer, kind, topic, mode),
         :ok <- fresh_shadow(kind, topic, before, mode),
         :ok <- backfill(kind, topic, before, mode, store, opts) |> undo_on_error(at, before),
         do: mark_local(k, store, kind, topic)
  end

  defp set_mode(%{k: k, kind: kind, topic: topic, store: store, writer: writer}, mode) do
    with {:ok, _} <- Switch.set(store, writer, kind, topic, mode), do: mark_local(k, store, kind, topic)
  end

  # a new shadow run is judged on its own counters only (the node resets its own when it applies the switch)
  defp fresh_shadow(kind, topic, before, "shadow") when before != "shadow", do: Shadow.reset(kind, topic)
  defp fresh_shadow(_kind, _topic, _before, _mode), do: :ok

  defp undo_on_error(:ok, _at, _before), do: :ok

  defp undo_on_error(error, at, before) do
    _ = set_mode(at, before)
    error
  end

  defp known(kind) do
    case Kinds.get(kind) do
      nil -> {:error, {:unknown_kind, kind}}
      k -> {:ok, k}
    end
  end

  defp mode_ok(mode), do: if(mode in Switch.modes(), do: :ok, else: {:error, {:bad_mode, mode}})

  defp monitors_ok(_kind, _topic, "old", _opts), do: :ok

  defp monitors_ok(kind, topic, mode, opts) do
    case monitor_result(opts) do
      :down -> {:error, {:monitors, :down}}
      result -> Monitors.allow?(kind, topic, mode, result)
    end
  end

  # the monitor result (nil before the first pass), or :down when it cannot be read
  defp monitor_result(opts) do
    case Keyword.get_lazy(opts, :monitors, &Monitors.current/0) do
      f when is_function(f, 0) -> f.()
      r -> r
    end
  catch
    :exit, _ -> :down
    :error, _ -> :down
  end

  # a flip to new: a clean shadow run, then a fresh backup
  defp forward_ok(k, kind, topic, before, mode, opts) do
    with :ok <- shadow_ok(kind, topic, before, mode, opts), do: backup_first(k, kind, topic, before, mode, opts)
  end

  defp shadow_ok(_kind, _topic, "new", "new", _opts), do: :ok

  defp shadow_ok(kind, topic, "shadow", "new", opts) do
    window = opts[:min_shadow_ms] || @min_shadow_ms
    report = shadow_fun(opts).(kind, topic)

    if clean?(report, window, opts[:now_ms] || now()),
      do: :ok,
      else: {:error, {:shadow_not_clean, %{window_ms: window, report: report}}}
  end

  defp shadow_ok(_kind, _topic, before, "new", _opts), do: {:error, {:not_in_shadow, before}}
  defp shadow_ok(_kind, _topic, _before, _mode, _opts), do: :ok

  defp shadow_fun(opts), do: opts[:shadow] || fn k, t -> shadow_report(k, t, opts) end

  # ---- backup ----

  # a flip to new is the one that starts writing the topic's records path for real: copy the store first
  defp backup_first(k, kind, topic, before, "new", opts) when before != "new" do
    run =
      case Keyword.get(opts, :backup, true) do
        false -> nil
        f when is_function(f, 1) -> f
        _ -> if machine_kind?(k), do: nil, else: &backup_topic(&1, opts)
      end

    case run && run.(topic) do
      nil ->
        :ok

      {:ok, path} ->
        Logger.info("records flip #{kind} #{topic} to new: backup #{path}")
        :ok

      {:error, why} ->
        {:error, {:backup_failed, why}}
    end
  end

  defp backup_first(_k, _kind, _topic, _before, _mode, _opts), do: :ok

  @doc """
  A fresh verified copy of `topic`'s store (`Polianka.EventStore.snapshot/3`). A topic homed on this machine (its
  `cli.sock` under the topics dir) is copied by its node, which holds the file's lock (the `backup` verb of
  `Polianka.TopicNode.CliSocket`, into `<topic dir>/backups/`). A topic no node homes here and the hub does not
  link (hub-hosted) is copied from the hub-held store (`Polianka.Topic.Store.name/1`) into
  `<backup_dir>/records/<topic>/`. Returns `{:ok, path}`, `{:error, :node_down}` (the node does not answer),
  `{:error, :node_not_local}` (linked from another machine, or homed on a node the catalog names and no link is up:
  run it there), `{:error, {:unknown_topic, topic}}` (no node homes it and the hub holds no event of it), or an error
  labelled by its source: `{:catalog, _}` (the owner catalog, read without writing), `{:store, _}` (the hub-held
  store), `{:snapshot, _}` (the copy itself), `{:node, _}` (the node's reply).

  Options: `topics_dir` (`Polianka.Machine.Pages.topics_dir/0`), `backup_dir` (`config :backup_dir`),
  `topic_store`, `catalog_store` (`Polianka.EventStore`), `hub`, `backup_ms` (10 min).
  """
  def backup_topic(topic, opts \\ []) when is_binary(topic) do
    timeout = opts[:backup_ms] || 600_000
    dir = Paths.valid_id?(topic) && topic_dir(topic, opts)

    cond do
      not Paths.valid_id?(topic) ->
        {:error, {:bad_topic, topic}}

      dir && File.exists?(Path.join(dir, "cli.sock")) ->
        ask_backup(Path.join(dir, "cli.sock"), timeout)

      dir && File.exists?(Path.join(dir, "topic.db")) ->
        {:error, :node_down}

      topic in live_topics(opts) ->
        {:error, :node_not_local}

      true ->
        hub_hosted_backup(topic, opts, timeout)
    end
  end

  # Only a topic the hub really hosts is copied from the hub-held store: a topic homed on a node of another machine
  # (catalog owner `topic_node`) whose link is down, or a topic with no events at all, would otherwise "back up"
  # a store that holds no real copy of it and let the flip go ahead.
  defp hub_hosted_backup(topic, opts, timeout) do
    store = opts[:topic_store] || Polianka.Topic.Store.name(topic)
    catalog = opts[:catalog_store] || Polianka.EventStore

    case catalog_row(catalog, topic) do
      {:ok, %{"owner" => "topic_node"}} ->
        {:error, :node_not_local}

      {:ok, _} ->
        case Polianka.EventStore.Reader.last_seq(store, topic) do
          n when is_integer(n) and n > 0 -> hub_backup(topic, opts, timeout)
          n when is_integer(n) -> {:error, {:unknown_topic, topic}}
          e -> {:error, {:store, e}}
        end

      e ->
        e
    end
  end

  # read only: a backup must not hand a record back to the entity row (`Catalog.get!/2` would)
  defp catalog_row(catalog, topic) do
    {:ok, Polianka.TopicLink.Catalog.peek!(catalog, topic)}
  rescue
    e -> {:error, {:catalog, Exception.message(e)}}
  catch
    :exit, why -> {:error, {:catalog, why}}
  end

  defp topic_dir(topic, opts) do
    case opts[:topics_dir] || Polianka.Machine.Pages.topics_dir() do
      d when is_binary(d) -> Path.join(d, topic)
      _ -> nil
    end
  end

  defp hub_backup(topic, opts, timeout) do
    store = opts[:topic_store] || Polianka.Topic.Store.name(topic)

    case opts[:backup_dir] || Polianka.Config.get(:backup_dir) do
      root when is_binary(root) ->
        dest = Path.join([root, "records", topic, "records-#{stamp()}.db"])

        case Polianka.EventStore.snapshot(store, dest, timeout) do
          {:ok, info} -> {:ok, info.path}
          {:error, why} -> {:error, {:snapshot, why}}
        end

      _ ->
        {:error, :no_backup_dir}
    end
  catch
    :exit, why -> {:error, {:store, why}}
  end

  defp stamp, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> Calendar.strftime("%Y%m%dT%H%M%S.%fZ")

  # one request line to the node's cli.sock; it closes the connection after its one reply line
  defp ask_backup(sock, timeout) do
    until = System.monotonic_time(:millisecond) + timeout

    case :gen_tcp.connect({:local, sock}, 0, [:binary, active: false, packet: :raw], 1_000) do
      {:ok, s} ->
        try do
          with :ok <- :gen_tcp.send(s, JSON.encode!(%{"verb" => "backup"}) <> "\n"),
               {:ok, bin} <- recv(s, [], until),
               do: decode_backup(bin)
        after
          :gen_tcp.close(s)
        end

      {:error, _} ->
        {:error, :node_down}
    end
  end

  defp recv(s, acc, until) do
    case :gen_tcp.recv(s, 0, max(until - System.monotonic_time(:millisecond), 0)) do
      {:ok, b} -> recv(s, [acc | b], until)
      {:error, :closed} -> {:ok, IO.iodata_to_binary(acc)}
      {:error, :timeout} -> {:error, :node_down}
      {:error, why} -> {:error, why}
    end
  end

  defp decode_backup(""), do: {:error, :node_down}

  defp decode_backup(bin) do
    case JSON.decode(bin) do
      {:ok, %{"ok" => true, "path" => p}} -> {:ok, p}
      {:ok, %{"error" => e}} -> {:error, {:node, e}}
      _ -> {:error, {:node, :bad_reply}}
    end
  end

  @doc "`backup_topic/2` for `scripts/records-flip.sh --backup`: prints the path or a `records-flip: no backup:` line."
  def cli_backup(topic, opts \\ []) do
    case backup_topic(topic, opts) do
      {:ok, path} -> IO.puts("records-flip: backup #{path}")
      {:error, why} -> IO.puts("records-flip: no backup: #{inspect(why)}")
    end
  end

  @doc "`flip/4` for `scripts/records-flip.sh`: prints the result, and a `records-flip: no flip:` line on an error."
  def cli_flip(kind, topic, mode, opts \\ []) do
    r = flip(kind, topic, mode, opts)
    IO.puts(inspect(r, pretty: true))

    case r do
      {:error, {:backup_failed, why}} ->
        IO.puts("records-flip: no flip: the backup before new failed (#{inspect(why)}); --no-backup to skip it")

      {:error, why} ->
        IO.puts("records-flip: no flip: #{inspect(why, limit: 5)}")

      _ ->
        :ok
    end
  end

  # `Shadow.clean_for?/4` on a report (which may come from the node)
  @doc false
  def clean?(%{same: 0, explained: 0}, _window, _now), do: false

  def clean?(%{first_ms: first, last_diff_ms: last}, window, now) when is_integer(first) or is_integer(last),
    do: now - (last || first) >= window

  def clean?(_report, _window, _now), do: false

  defp home_store(kind, opts) do
    if machine_kind?(kind), do: machine_store(opts), else: {:ok, hub_store(opts)}
  end

  # `release` is a hub-home kind whose switch the machine agent reads, per host, from its own store
  @machine_read ~w(release)

  @doc "True when `kind`'s switch is read from the machine agent's store."
  def machine_kind?(kind) when is_binary(kind) do
    case Kinds.get(kind) do
      nil -> false
      k -> machine_kind?(Map.put(k, :name, kind))
    end
  end

  def machine_kind?(%{home: :machine}), do: true
  def machine_kind?(%{name: name}), do: name in @machine_read
  def machine_kind?(_), do: false

  defp machine_store(opts) do
    case Keyword.get_lazy(opts, :machine_store, &Polianka.Machine.Agent.store/0) do
      nil -> {:error, :no_machine_store}
      store -> {:ok, store}
    end
  end

  defp hub_store(opts), do: opts[:store] || Polianka.EventStore

  defp backfill(kind, topic, "old", mode, store, opts) when mode != "old" do
    with true <- Keyword.get(opts, :backfill, true),
         {mod, fun} <- Keyword.get(opts, :backfills, @backfills)[kind] do
      case apply(mod, fun, [store]) do
        {:ok, done} ->
          Logger.info("records migrate: #{kind} on #{topic} backfilled #{inspect(done, limit: 10)}")
          :ok

        e ->
          {:error, {:backfill, e}}
      end
    else
      _ -> :ok
    end
  end

  defp backfill(_kind, _topic, _before, _mode, _store, _opts), do: :ok

  # hub and machine kinds run where the switch is stored and read it at use
  defp mark_local(%{home: :topic}, _store, _kind, _topic), do: :ok

  defp mark_local(_k, store, kind, topic) do
    case Switch.applied(store, kind, topic, "applied by the flip") do
      {:ok, _} -> :ok
      e -> e
    end
  end

  defp deadline(opts), do: System.monotonic_time(:millisecond) + (opts[:wait_ms] || @wait_ms)

  defp wait(store, kind, topic, mode, deadline, poll) do
    row = row(store, kind, topic)

    cond do
      row.caught_up -> {:ok, %{kind: kind, topic: topic, mode: mode, version: row.wanted_version}}
      System.monotonic_time(:millisecond) >= deadline -> {:error, {:not_caught_up, row}}
      true -> sleep_wait(store, kind, topic, mode, deadline, poll)
    end
  end

  defp sleep_wait(store, kind, topic, mode, deadline, poll) do
    Process.sleep(poll)
    wait(store, kind, topic, mode, deadline, poll)
  end

  defp row(store, kind, topic) do
    %{wanted: w, seen: s} = pair = Store.pair(store, "switch", Switch.id(kind, topic))

    %{
      kind: kind,
      topic: topic,
      mode: Switch.stored_mode(store, kind, topic),
      wanted_version: w && w.version,
      seen_version: s && s.seen_version,
      caught_up: w == nil or Store.caught_up?(pair)
    }
  end

  # ---- status ----

  @doc """
  One row per switch record and per kind × live topic: `%{kind, topic, mode, seen_version, wanted_version,
  caught_up, shadow, monitors}` (`mode` is the stored mode; under rollback every kind runs `"old"`). Options:
  `store`, `machine_store`, `topics` (default: linked topics and topics with a switch), `monitors`.
  """
  def status(opts \\ []) do
    hub = hub_store(opts)
    machine = Keyword.get_lazy(opts, :machine_store, &Polianka.Machine.Agent.store/0)
    result = monitor_result(opts)
    rows = Enum.map(hub_rows(hub, opts), &{hub, &1}) ++ Enum.map(machine_rows(machine), &{machine, &1})

    for {store, {k, t}} <- rows do
      r = row(store, k, t)
      Map.merge(r, %{shadow: shadow_line(row_shadow(r, opts)), monitors: blocking(k, t, result)})
    end
  end

  # a kind off old is compared where it runs (`shadow_report/3`, asking the node for topic kinds); an old row
  # reads the local counters only, so a status pass asks the nodes only about switched kinds
  defp row_shadow(%{mode: "old", kind: k, topic: t}, _opts), do: Shadow.report(k, t)
  defp row_shadow(%{kind: k, topic: t}, opts), do: shadow_fun(opts).(k, t)

  # every non-machine kind × topic (live or with a switch), and every stored switch
  defp hub_rows(hub, opts) do
    stored = Switch.table(hub)
    topics = Enum.uniq(Keyword.get_lazy(opts, :topics, fn -> live_topics(opts) end) ++ Map.keys(stored))
    kinds = for k <- Kinds.names(), k != Switch.kind(), not machine_kind?(k), do: k
    all = for t <- topics, k <- kinds, into: MapSet.new(), do: {k, t}

    stored
    |> Enum.reduce(all, fn {t, m}, acc -> Enum.into(Map.keys(m), acc, &{&1, t}) end)
    |> Enum.sort()
  end

  defp machine_rows(nil), do: []
  defp machine_rows(machine), do: Enum.sort(for {t, m} <- Switch.table(machine), k <- Map.keys(m), do: {k, t})

  defp blocking(_kind, _topic, nil), do: :no_result
  defp blocking(_kind, _topic, :down), do: :down
  defp blocking(kind, topic, result), do: Monitors.blocking(kind, topic, result)

  defp shadow_line(%{same: s, differ: d, explained: e}), do: "#{s}/#{d}/#{e}"

  defp live_topics(opts) do
    hub = opts[:hub] || Polianka.TopicLink.Hub

    if is_atom(hub) and Process.whereis(hub) == nil,
      do: [],
      else: hub |> Hub.links() |> Map.keys()
  catch
    :exit, _ -> []
  end

  @doc "`status/1` as a table on stdout (rollback state first). Rows with no switch and mode old are summed."
  def print_status(opts \\ []) do
    rows = status(opts)
    {quiet, shown} = Enum.split_with(rows, &(&1.wanted_version == nil and &1.monitors in [[], :no_result, :down]))

    IO.puts("records rollback: #{if Switch.rollback?(), do: "ON (every kind runs old)", else: "off"}")
    IO.puts(fmt(["kind", "topic", "mode", "wanted", "seen", "ok", "shadow s/d/e", "monitors"]))

    for r <- shown do
      mon = if is_list(r.monitors), do: Enum.join(r.monitors, ","), else: to_string(r.monitors)
      ok = if r.caught_up, do: "yes", else: "NO"
      IO.puts(fmt([r.kind, r.topic, r.mode, r.wanted_version, r.seen_version, ok, r.shadow, mon]))
    end

    IO.puts("(#{length(quiet)} more kind×topic rows: no switch record, old)")
    :ok
  end

  defp fmt(cols) do
    cols
    |> Enum.zip([14, 24, 7, 7, 7, 4, 13, 0])
    |> Enum.map_join(" ", fn {c, w} -> String.pad_trailing(to_string(c || "-"), w) end)
    |> String.trim_trailing()
  end

  # ---- shadow ----

  @doc """
  The shadow report of `kind` on `topic`: hub and machine kinds compare where they run (here); a topic kind
  compares on its node, asked over the topic link (`records_shadow`) and summed with any hub-side counts.
  """
  def shadow_report(kind, topic, opts \\ []) do
    local = Shadow.report(kind, topic)

    with %{home: :topic} <- Kinds.get(kind),
         {:ok, map} <- ask_node(opts[:hub] || Polianka.TopicLink.Hub, topic, kind) do
      merge(local, from_json(map))
    else
      _ -> local
    end
  end

  defp ask_node(hub, topic, kind) do
    Hub.ask(hub, topic, "records_shadow", %{"kind" => kind}, 10_000)
  catch
    :exit, _ -> {:error, :no_hub}
  end

  @doc "Node side of `records_shadow` (`Polianka.TopicLink.CopyCheck.answer/4`): the local report as JSON."
  def answer_shadow(topic, %{"kind" => kind}) when is_binary(kind) do
    r = Shadow.report(kind, topic)

    {:ok,
     %{
       "same" => r.same,
       "differ" => r.differ,
       "explained" => r.explained,
       "first_ms" => r.first_ms,
       "last_diff_ms" => r.last_diff_ms,
       "last_diffs" => Enum.map(r.last_diffs, &inspect(&1, limit: 20, printable_limit: 500))
     }}
  end

  def answer_shadow(_topic, _args), do: {:error, "records_shadow needs a kind"}

  defp from_json(m) do
    %{
      same: m["same"] || 0,
      differ: m["differ"] || 0,
      explained: m["explained"] || 0,
      first_ms: m["first_ms"],
      last_diff_ms: m["last_diff_ms"],
      last_diffs: m["last_diffs"] || []
    }
  end

  defp merge(a, b) do
    %{
      same: a.same + b.same,
      differ: a.differ + b.differ,
      explained: a.explained + b.explained,
      first_ms: min_nil(a.first_ms, b.first_ms),
      last_diff_ms: max_nil(a.last_diff_ms, b.last_diff_ms),
      last_diffs: a.last_diffs ++ b.last_diffs
    }
  end

  defp min_nil(nil, b), do: b
  defp min_nil(a, nil), do: a
  defp min_nil(a, b), do: min(a, b)
  defp max_nil(nil, b), do: b
  defp max_nil(a, nil), do: a
  defp max_nil(a, b), do: max(a, b)

  # ---- rollback ----

  @doc """
  Turn the records rollback flag on: every kind on every topic reads `"old"` at once; stored modes are kept.
  Written to the user config layer (`layer: :user`, default; every BEAM reading that file sees it after its
  config reload, `Polianka.Config.Loader` polls it every 5 s) or this node's app env (`layer: :runtime`). Tests pass
  `layer: :test`. A node on another host with its own home directory does not read the hub's file: roll it back with
  per-topic flips to `"old"` from here, or run `rollback_all(layer: :runtime)` on that node.
  """
  def rollback_all(opts \\ []), do: put_rollback(true, opts[:layer] || :user)

  @doc "Clear the rollback flag: the stored modes apply again."
  def rollback_off(opts \\ []), do: put_rollback(nil, opts[:layer] || :user)

  defp put_rollback(v, :test) do
    if v, do: Polianka.Config.put_test(:records_rollback, true), else: Polianka.Config.delete_test(:records_rollback)
    :ok
  end

  defp put_rollback(v, :runtime), do: Polianka.Config.put_runtime(:records_rollback, v == true)

  defp put_rollback(v, :user) do
    case Polianka.Config.write_user(:records_rollback, v) do
      :ok -> :ok
      {:error, why} -> {:error, why}
    end
  end

  # ---- node side ----

  @doc """
  Node side (called by `Polianka.Records.Link` on every tick): pull the hub's switch records of `topic` (wanted
  halves, own cursor), and for each switch of a `home: :topic` kind not yet applied here write its seen half
  (`Switch.applied/4`: the node's reconcilers read the switch at use, so the stored mode is what runs) and push it
  to the hub. Switches of hub kinds are the hub's to apply (`flip/4` marks them), so the node never writes their
  seen half. Applying `"shadow"` resets the node's shadow counters of that kind.
  `{:ok, applied_count}` or `{:error, reason}`.
  """
  def sync_switches(store, topic, link \\ Polianka.TopicNode.Link) do
    cursor = Store.cursor(store, @reader, "hub")

    with {:ok, {recs, next}} <- since(link, topic, cursor),
         {:ok, _} <- copy(store, recs, next),
         seen = apply_switches(store, topic),
         :ok <- push(link, seen) do
      {:ok, length(seen)}
    else
      :no_cap -> {:error, :no_cap}
      {:ok, other} -> {:error, {:bad_answer, other}}
      {:error, _} = e -> e
    end
  end

  defp since(link, topic, cursor) do
    RecordsLink.since(link, topic, cursor, kinds: [Switch.kind()])
  catch
    :exit, why -> {:error, {:link_down, why}}
  end

  defp copy(store, recs, next) do
    ops = for(%Record{half: "wanted"} = r <- recs, do: {:copy, r}) ++ [{:cursor, @reader, "hub", next}]
    Store.write(store, "copy:hub", ops)
  end

  defp apply_switches(store, topic) do
    for {kind, mode} <- store |> Switch.table(topic) |> Map.get(topic, %{}),
        node_kind?(kind),
        not Switch.applied?(store, kind, topic),
        {:ok, %Record{} = seen} <- [apply_switch(store, kind, topic, mode)],
        do: seen
  end

  defp apply_switch(store, kind, topic, mode) do
    if mode == "shadow", do: Shadow.reset(kind, topic)
    Switch.applied(store, kind, topic)
  end

  defp node_kind?(kind), do: match?(%{home: :topic}, Kinds.get(kind)) and not machine_kind?(kind)

  defp push(_link, []), do: :ok

  defp push(link, seen) do
    case Polianka.TopicNode.Link.ask(link, "records_push", %{"records" => Enum.map(seen, &Record.to_map/1)}) do
      {:ok, %{"acked" => _}} -> :ok
      other -> {:error, {:push, other}}
    end
  catch
    :exit, why -> {:error, {:link_down, why}}
  end

  defp now, do: System.system_time(:millisecond)
end
