defmodule Polianka.BuildSlots do
  @moduledoc """
  Warm build slots (§7.2): K (default 4) `CARGO_TARGET_DIR`s per (repo, toolchain). A build
  leases the free slot whose last built commit is nearest its base; no two builds share a slot.
  Leases are held by a monitored owner and freed on its exit (§13a).

  sccache: when `sccache` is on PATH, `env/1` adds `RUSTC_WRAPPER`, `SCCACHE_DIR` (in
  `cache_dir`), `SCCACHE_CACHE_SIZE=30G` and `CARGO_INCREMENTAL=0`; otherwise it logs once and
  leaves them out.

  Children for Edge.Supervisor: `{Polianka.BuildSlots, cache_dir: dir}`.
  """
  use Supervisor
  require Logger

  alias Polianka.BuildSlots.{Pool, TestCache}
  alias Polianka.TopicNode.Slots

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    cache_dir = Path.expand(Keyword.get(opts, :cache_dir, default_cache_dir()))
    :persistent_term.put({__MODULE__, :cache_dir}, cache_dir)
    :persistent_term.put({__MODULE__, :k}, Keyword.get(opts, :k, 4))

    children = [
      {Registry, keys: :unique, name: Polianka.BuildSlots.Registry},
      {DynamicSupervisor, name: Polianka.BuildSlots.Pools, strategy: :one_for_one},
      {TestCache, path: Path.join(cache_dir, "test-results.dets")}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  def cache_dir, do: :persistent_term.get({__MODULE__, :cache_dir}, default_cache_dir())
  defp default_cache_dir, do: Path.join(System.user_home!(), ".cache/polianka")

  @doc """
  Lease a slot for a build of `repo` at `base` (sha). Waits up to `timeout` (default 10 s;
  `0` = don't wait) for a free slot. Options: `owner` (default caller), `timeout`, `k`.
  Returns `{:ok, lease}` with `lease = %{id, dir, slot, commit, env}` or `{:error, :busy | :timeout}`.
  """
  def lease(repo, toolchain, base, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, Polianka.Config.get(:singleton_call_ms))
    owner = Keyword.get(opts, :owner, self())

    with {:ok, pid} <- pool(repo, toolchain, opts) do
      slots = Pool.call(pid, :slots, Polianka.Config.get(:singleton_call_ms))
      ranking = rank(repo, base, slots)
      deadline = System.monotonic_time(:millisecond) + timeout

      case Pool.call(pid, {:lease, ranking, owner, deadline}, timeout + 1_000) do
        {:ok, l} -> cross_node(l, pid, owner)
        e -> e
      end
    end
  end

  # inside a topic node with cross-node locks on, a slot dir is also locked against other nodes
  defp cross_node(l, pool, owner) do
    if Slots.enabled?() do
      case Slots.hold(Path.join(l.dir, ".polianka-slot.lock"), owner) do
        {:ok, hold} ->
          {:ok, l |> Map.put(:env, env(l.dir)) |> Map.put(:hold, hold)}

        {:error, :busy} ->
          Pool.call(pool, {:release, l.id, nil}, Polianka.Config.get(:singleton_call_ms))
          {:error, :busy}
      end
    else
      {:ok, Map.put(l, :env, env(l.dir))}
    end
  end

  @doc "Release a lease; `built` is the commit now in the slot (nil = unknown / failed build)."
  def release(%{pool: pid, id: id} = l, built \\ nil) do
    Slots.release_hold(l[:hold])
    Pool.call(pid, {:release, id, built}, Polianka.Config.get(:singleton_call_ms))
  end

  def status(repo, toolchain) do
    with {:ok, pid} <- pool(repo, toolchain, []), do: Pool.call(pid, :status, Polianka.Config.get(:singleton_call_ms))
  end

  @doc "Build env for a slot dir: CARGO_TARGET_DIR plus the sccache settings when installed."
  def env(dir) do
    [{"CARGO_TARGET_DIR", dir} | sccache_env()]
  end

  def sccache_env do
    case :persistent_term.get({__MODULE__, :sccache}, :unset) do
      :unset ->
        e =
          case System.find_executable("sccache") do
            nil ->
              Logger.info("build_slots: sccache not installed, builds run without RUSTC_WRAPPER")
              []

            bin ->
              [
                {"RUSTC_WRAPPER", bin},
                {"SCCACHE_DIR", Path.join(cache_dir(), "sccache")},
                {"SCCACHE_CACHE_SIZE", "30G"},
                {"CARGO_INCREMENTAL", "0"}
              ]
          end

        :persistent_term.put({__MODULE__, :sccache}, e)
        e

      e ->
        e
    end
  end

  defp pool(repo, toolchain, opts) do
    repo = Path.expand(repo)
    key = {repo, toolchain}

    case Registry.lookup(Polianka.BuildSlots.Registry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        k = Keyword.get(opts, :k, :persistent_term.get({__MODULE__, :k}, 4))
        root = Path.join([cache_dir(), "slots", slug(repo), slug(toolchain)])

        case DynamicSupervisor.start_child(Polianka.BuildSlots.Pools, {Pool, key: key, k: k, root: root}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          e -> e
        end
    end
  end

  defp slug(s) do
    h = :crypto.hash(:sha256, s) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    (s |> Path.basename() |> String.replace(~r/[^A-Za-z0-9._-]/, "_")) <> "-" <> h
  end

  # Distance from base to each slot's commit, computed in the caller (git never runs in the
  # pool process): 0 same commit, else commits on either side, nil commit = far.
  defp rank(_repo, _base, {:error, _}), do: []

  defp rank(repo, base, slots) do
    for %{slot: n, commit: c} <- slots do
      d =
        cond do
          c == nil or base == nil -> 1_000_000
          c == base -> 0
          true -> distance(repo, base, c)
        end

      {n, d}
    end
    |> Enum.sort_by(&elem(&1, 1))
  end

  defp distance(repo, a, b) do
    case Polianka.Worktrees.Git.run(repo, ["rev-list", "--count", "#{a}...#{b}"], timeout: 2_000) do
      {:ok, out} -> out |> String.trim() |> String.to_integer()
      _ -> 999_999
    end
  end
end
