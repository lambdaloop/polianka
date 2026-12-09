defmodule Polianka.TopicNode.Holders do
  @moduledoc """
  The node's own check that someone still needs it (D2, C8), and the pin on its release (C4).

  Every `holders_ms` (10 s) it looks at the holders registered on cli.sock: a holder whose pid is gone
  is dropped, a `tui` holder whose presence file (bin/polianka, one file per host and pid, refreshed
  every 5 s, valid for `presence_ttl_ms`) went stale is dropped too. After `empty_checks` (2) checks in
  a row with no holder left the topic is closed with the cause `holder_gone`, which ends the node.
  This timer can only stop the node: it never starts a session, a topic or a node.

  The release pin: while the node runs it holds a shared lock on `<release>/.in-use` and writes the
  release directory to `topics/<id>/release`, so `Polianka.Janitor` leaves that release alone. A hot load
  into the node (cli.sock `hot_load`) pins the new release as well (`pin_release/3`): the marker then names
  the release whose modules run, and the lock on the boot release stays (its ERTS and deps still run).

  The release this BEAM runs from (`running_release/0`) is locked too: `boot_lock/1` takes its shared lock on the
  first check, and retries on later checks until it holds it. A node that booted before this lock existed takes it
  once the new code is loaded (a hot load is enough). Without it the janitor prunes the release a running node runs
  from, and its MuonTrap path breaks (`enoent`).
  """
  use GenServer
  require Logger

  alias Polianka.Edge.Runtime.Cause
  alias Polianka.Persist.Raw
  alias Polianka.TopicNode.{CliSocket, Flock}

  @holders_ms 10_000
  @presence_ttl_ms 20_000
  @empty_checks 2

  @doc """
  Which of `holders` (the cli.sock map) are still alive. Pure: `alive_fun.(pid_string)` and
  `fresh_fun.(pid_string)` answer for the process and the presence file; a `tui` holder newer than
  `grace_ms` counts before its first presence file exists.
  """
  @spec live(map(), integer(), keyword()) :: [String.t()]
  def live(holders, now_ms, opts) do
    alive = Keyword.fetch!(opts, :alive_fun)
    fresh = Keyword.fetch!(opts, :fresh_fun)
    grace = Keyword.get(opts, :grace_ms, @presence_ttl_ms)

    for {pid, info} <- holders,
        alive.(pid),
        info["kind"] != "tui" or fresh.(pid) or now_ms - since_ms(info) < grace,
        do: pid
  end

  defp since_ms(%{"since" => iso}) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> 0
    end
  end

  defp since_ms(_), do: 0

  @doc "A process is alive when `/proc/<pid>` exists."
  @spec alive?(String.t()) :: boolean()
  def alive?(pid), do: Regex.match?(~r/^\d+$/, pid) and File.dir?("/proc/" <> pid)

  @doc "True when a presence file `<host>.<pid>` under `dir` was touched within `ttl_ms`."
  @spec presence_fresh?(Path.t() | nil, String.t(), integer(), integer()) :: boolean()
  def presence_fresh?(nil, _pid, _ttl, _now), do: false

  def presence_fresh?(dir, pid, ttl_ms, now_ms) do
    dir
    |> Path.join("*/*." <> pid)
    |> Path.wildcard()
    |> Enum.any?(fn f ->
      case File.stat(f, time: :posix) do
        {:ok, %{mtime: m}} -> now_ms - m * 1000 <= ttl_ms
        _ -> false
      end
    end)
  end

  @doc "The default presence directory of bin/polianka."
  @spec default_presence_dir() :: Path.t()
  def default_presence_dir do
    System.get_env("POLIANKA_PRESENCE_DIR") ||
      Path.join([
        System.get_env("XDG_STATE_HOME") || Path.join(System.get_env("HOME") || "/tmp", ".local/state"),
        "polianka",
        "attached"
      ])
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Pin one more release (after a hot load): true when its `.in-use` lock is held and the marker names it."
  @spec pin_release(GenServer.server(), Path.t(), Path.t() | nil) :: boolean()
  def pin_release(server \\ __MODULE__, release, topics_dir),
    do: GenServer.call(server, {:pin_release, release, topics_dir}, 10_000)

  @impl true
  def init(opts) do
    cfg = Keyword.get(opts, :cfg, [])

    st = %{
      id: cfg[:id],
      cli: opts[:cli] || CliSocket,
      ms: opts[:holders_ms] || @holders_ms,
      ttl: opts[:presence_ttl_ms] || @presence_ttl_ms,
      presence_dir: Keyword.get(opts, :presence_dir, default_presence_dir()),
      need: opts[:empty_checks] || @empty_checks,
      empty: 0,
      pin: pin(cfg[:release_dir], cfg[:topics_dir], cfg[:id]),
      boot_dir: opts[:boot_release]
    }

    st = boot_lock(st)
    schedule(st)
    {:ok, st}
  end

  @impl true
  # the extra pins live under a key added on first use, so the state of a running node keeps its shape
  def handle_call({:pin_release, release, topics_dir}, _from, st) do
    case pin(release, topics_dir, st.id) do
      nil -> {:reply, false, Map.put(st, :pin_wanted, {release, topics_dir})}
      port -> {:reply, true, st |> Map.delete(:pin_wanted) |> Map.update(:pins, [port], &[port | &1])}
    end
  end

  @impl true
  def handle_info(:check, st) do
    st = st |> boot_lock() |> retry_pin() |> check()
    schedule(st)
    {:noreply, st}
  end

  # the pin is a port owned by this process: it dies with it, which drops the lock
  def handle_info({port, _}, st) when is_port(port), do: {:noreply, st}
  def handle_info(_msg, st), do: {:noreply, st}

  defp schedule(st), do: Process.send_after(self(), :check, st.ms)

  defp check(st) do
    case safe_holders(st.cli) do
      nil -> st
      holders -> check(st, holders)
    end
  end

  defp check(st, holders) do
    now = System.system_time(:millisecond)

    live =
      live(holders, now,
        alive_fun: &alive?/1,
        fresh_fun: &presence_fresh?(st.presence_dir, &1, st.ttl, now),
        grace_ms: st.ttl
      )

    if live == [] and holders != %{},
      do: Cause.log(st.id, nil, Cause.new("holder_gone", %{"detail" => "every holder is gone"}))

    for pid <- Map.keys(holders), pid not in live, do: CliSocket.drop_holder(st.cli, pid)
    next(st, live == [])
  end

  defp next(st, false), do: %{st | empty: 0}

  defp next(%{empty: n, need: need} = st, true) when n + 1 >= need do
    Cause.log(st.id, nil, Cause.new("holder_gone", %{"detail" => "no holder for #{need} checks"}))
    CliSocket.close(st.cli)
    %{st | empty: 0}
  end

  defp next(st, true), do: %{st | empty: st.empty + 1}

  defp safe_holders(cli) do
    CliSocket.holders(cli)
  catch
    :exit, reason ->
      Logger.warning("topic node holders: cli.sock not answering (#{inspect(reason)})")
      nil
  end

  # a pin that failed (its lock file could not be opened yet) is tried again on every check until it holds
  defp retry_pin(%{pin_wanted: {release, topics_dir}} = st) do
    case pin(release, topics_dir, st.id) do
      nil -> st
      port -> st |> Map.delete(:pin_wanted) |> Map.update(:pins, [port], &[port | &1])
    end
  end

  defp retry_pin(st), do: st

  defp pin(nil, _, _), do: nil

  defp pin(release, topics_dir, id) do
    if File.dir?(release), do: take_pin(release, topics_dir, id), else: gone_pin(release)
  end

  # Flock.take creates missing directories, so a pruned release must be refused before the lock is taken
  defp gone_pin(release) do
    Logger.warning("topic node: release #{release} is gone, not pinned")
    nil
  end

  defp take_pin(release, topics_dir, id) do
    lock = Path.join(release, ".in-use")

    case Flock.take(lock, mode: :shared) do
      {:ok, port} ->
        if topics_dir && id, do: Raw.write_atomic(:marker, Path.join([topics_dir, id, "release"]), release)
        port

      {:error, reason} ->
        Logger.warning("topic node: release #{release} not pinned (#{inspect(reason)}), retrying on the next check")
        nil
    end
  end

  @doc """
  The release directory this BEAM runs from (`<release>/lib/polianka-<vsn>` sits under it, next to `bin/`),
  or nil outside a built release (tests, dev checkouts).
  """
  @spec running_release() :: Path.t() | nil
  def running_release do
    case :code.lib_dir(:polianka) do
      {:error, _} ->
        nil

      lib ->
        root = Path.expand(Path.join(to_string(lib), "../.."))
        if File.dir?(Path.join(root, "bin")) and File.dir?(Path.join(root, "lib")), do: root
    end
  end

  # the shared lock on the running release, kept by the janitor from pruning it. Skipped when the dir is gone (the
  # node then needs a restart onto a present release). Old states (before this key existed) read as nil, not crash.
  defp boot_lock(st) do
    dir = Map.get(st, :boot_dir) || running_release()

    if Map.get(st, :boot) == nil and dir != nil and File.dir?(dir) do
      case Flock.take(Path.join(dir, ".in-use"), mode: :shared) do
        {:ok, port} ->
          Map.put(st, :boot, port)

        {:error, reason} ->
          if Map.get(st, :boot_err) != reason,
            do: Logger.warning("topic node: boot release #{dir} not locked (#{inspect(reason)})")

          Map.put(st, :boot_err, reason)
      end
    else
      st
    end
  end
end
