defmodule Polianka.Worktrees.Repo do
  @moduledoc """
  One repository's worktrees (§7.1, §13a).

  - **Serial lane**: every ref or worktree-admin change (`worktree add/move/remove/prune`,
    branch create/delete, land) runs one at a time in a task; spawns and lands go ahead of
    background pool work. Checkouts inside a worktree (its own index and HEAD) run in parallel
    outside the lane. The GenServer itself never runs git, so it always answers.
  - **Spare pool**: `spares` worktrees at the main tip under `pool_dir`, detached, built in the
    background (`add --no-checkout` in the lane, then a parallel checkout outside it). A spare
    is ready only once `<spare>.ready` exists next to it. Spawn = `worktree move` + `git branch`
    + `symbolic-ref HEAD`, no file writes. Spares behind the tip are moved forward in place.
  - **Leases**: every handed-out worktree is leased to a monitored owner; on its exit the lease
    is dropped and the worktree listed as an orphan until adopted or recycled.
  - **Boot**: one `git worktree list` (no filesystem scan) to find existing spares.
  """
  alias Polianka.Persist.Raw

  use GenServer, restart: :transient

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:repo, :pool_dir, :target, :cap, :poll_ms, :checkout_timeout, :workers, :sync_ms]
    defstruct [
      :repo,
      :main,
      :pool_dir,
      :target,
      :cap,
      :poll_ms,
      :checkout_timeout,
      :workers,
      :sync_ms,
      tip: nil,
      ready?: false,
      # the trees of this repo (`git worktree list`, parsed), from boot, the 30 s poll and refresh_trees
      trees: nil,
      # path => %{state: :building | :ready | :refreshing | :taken, commit}
      spares: %{},
      leases: %{},
      orphans: MapSet.new(),
      serial: {:queue.new(), :queue.new()},
      serial_running: nil,
      tasks: %{},
      waiters: %{},
      done: %{},
      done_order: :queue.new(),
      notify: %{},
      pending_spawns: [],
      # spawns answered synchronously from a spare: id => caller, so a slow lane can turn the
      # answer into {:pending, handle} instead of letting the caller's call time out
      sync: %{},
      converted: %{},
      seq: 0
    ]
  end

  require Logger

  alias Polianka.Worktrees.{Dirty, Git}

  @done_keep 200

  def start_link(opts) do
    repo = Keyword.fetch!(opts, :repo)
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {Polianka.Worktrees.Registry, repo}})
  end

  # ---------------------------------------------------------------- init

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    repo = Keyword.fetch!(opts, :repo)
    name = Path.basename(repo)

    st = %State{
      repo: repo,
      main: Keyword.get(opts, :main),
      pool_dir: Path.expand(Keyword.get(opts, :pool_dir, Path.join([Path.dirname(repo), ".polianka-spares", name]))),
      target: Keyword.get(opts, :spares, Polianka.Config.get(:worktree_spares)),
      cap: Keyword.get(opts, :cap, Polianka.Config.get(:worktree_spares_cap)),
      poll_ms: Keyword.get(opts, :poll_ms, 30_000),
      checkout_timeout: Keyword.get(opts, :git_timeout, Polianka.Config.get(:repo_checkout_ms)),
      workers: Keyword.get(opts, :checkout_workers, 32),
      sync_ms: Keyword.get(opts, :sync_ms, 5_000)
    }

    {:ok, st, {:continue, :boot}}
  end

  @impl true
  def handle_continue(:boot, st) do
    File.mkdir_p!(st.pool_dir)
    main = st.main || detect_main(st.repo)

    case Git.rev(st.repo, "refs/heads/" <> main, timeout: 10_000) do
      {:ok, tip} ->
        st = %{st | main: main, tip: tip}

        st =
          run_free(
            st,
            fn ->
              Git.run(st.repo, ["worktree", "list", "--porcelain"], timeout: Polianka.Config.get(:repo_admin_ms))
            end,
            :boot_list
          )

        if st.poll_ms > 0, do: Process.send_after(self(), :poll, st.poll_ms)
        {:noreply, st}

      e ->
        # not a crash: a normal stop is not restarted, so a retry loop cannot exhaust the Repos supervisor
        Logger.warning("worktrees: no main branch #{main} in #{st.repo}, pool not started: #{inspect(e)}")
        {:stop, :normal, st}
    end
  end

  defp detect_main(repo), do: Git.default_branch(repo)

  # ---------------------------------------------------------------- calls

  @impl true
  def handle_call({:spawn, dest, branch, base, owner}, from, st),
    do: spawn_call(st, from, dest, branch, base || st.tip, owner)

  def handle_call({:await, handle}, from, st), do: await_call(st, from, handle)
  def handle_call({:adopt, path, owner}, _from, st), do: adopt_call(st, path, owner)
  def handle_call({:recycle, path, delete_branch}, from, st), do: recycle_call(st, from, path, delete_branch)
  def handle_call({:commit, path, message, paths}, from, st), do: commit_call(st, from, path, message, paths)
  def handle_call({:land, branch}, from, st), do: land_call(st, from, branch)
  def handle_call(:status, _from, st), do: {:reply, status(st), st}
  def handle_call(:trees, _from, st), do: {:reply, st.trees, st}
  def handle_call({:set_trees, trees}, _from, st), do: {:reply, :ok, %{st | trees: trees}}

  @impl true
  def handle_info({ref, result}, st) when is_reference(ref) and is_map_key(st.tasks, ref),
    do: {:noreply, task_done(st, ref, result)}

  def handle_info({:DOWN, ref, :process, _, reason}, st) when is_map_key(st.tasks, ref),
    do: {:noreply, task_crashed(st, ref, reason)}

  def handle_info({:DOWN, mref, :process, _pid, _}, st), do: {:noreply, owner_down(st, mref)}
  def handle_info({:sync_slow, id}, st), do: {:noreply, sync_slow(st, id)}
  def handle_info(:poll, st), do: {:noreply, poll(st)}
  def handle_info(_, st), do: {:noreply, st}

  # ---------------------------------------------------------------- calls

  defp spawn_call(st, from, dest, branch, base, owner) do
    cond do
      # a retry of a spawn that already finished (its caller timed out or crashed before the
      # answer): same dest and branch, answer with the existing lease instead of failing
      l = File.exists?(dest) && st.leases[dest] ->
        {:reply, spawn_retry(l, dest, branch, base), st}

      File.exists?(dest) ->
        {:reply, {:error, :dest_exists}, st}

      spare = ready_spare(st, base) ->
        st = put_in(st.spares[spare].state, :taken)
        {req, st} = sync_req(st, %{dest: dest, branch: branch, commit: base, owner: owner, from: from, handle: nil})
        # refill right away (taken spares do not count as live), behind the take in the lane
        {:noreply, st |> enqueue(:high, take_spare_fun(st, spare, req), {:spawn_moved, spare, req}) |> maintain()}

      # base is not the pool's tip (main moved since the last poll, or another commit): take any
      # ready spare and move its files to base in place, which rewrites only the changed files,
      # instead of a full checkout; re-read the tip so the remaining spares move forward
      spare = base != st.tip && any_ready_spare(st) ->
        if not upcoming_spare?(st, base), do: send(self(), :poll)
        st = put_in(st.spares[spare].state, :taken)

        {req, st} =
          sync_req(st, %{dest: dest, branch: branch, commit: base, owner: owner, from: from, handle: nil, reset: true})

        {:noreply, st |> enqueue(:high, take_spare_fun(st, spare, req), {:spawn_moved, spare, req}) |> maintain()}

      upcoming_spare?(st, base) ->
        {handle, st} = new_handle(st, from)
        req = %{dest: dest, branch: branch, commit: base, owner: owner, from: nil, handle: handle}
        {:reply, {:pending, handle}, %{st | pending_spawns: st.pending_spawns ++ [req]}}

      true ->
        {handle, st} = new_handle(st, from)
        req = %{dest: dest, branch: branch, commit: base, owner: owner, from: nil, handle: handle}
        st = enqueue(st, :high, fn -> fresh_add(st, req) end, {:fresh_added, req})
        {:reply, {:pending, handle}, st}
    end
  end

  defp spawn_retry(%{branch: branch, commit: base}, dest, branch, base),
    do: {:ok, %{path: dest, branch: branch, commit: base, from_spare: false}}

  defp spawn_retry(_lease, _dest, _branch, _base), do: {:error, :dest_exists}

  defp await_call(st, from, handle) do
    case Map.fetch(st.done, handle) do
      {:ok, res} -> {:reply, res, st}
      :error when is_map_key(st.notify, handle) -> {:noreply, update_in(st.waiters[handle], &[from | &1 || []])}
      :error -> {:reply, {:error, :unknown_handle}, st}
    end
  end

  defp adopt_call(st, path, owner) do
    branch = Map.get(Map.get(st.leases, path, %{}), :branch)
    st = drop_lease(st, path)
    st = lease(st, path, owner, branch, nil)
    {:reply, :ok, %{st | orphans: MapSet.delete(st.orphans, path)}}
  end

  defp recycle_call(st, from, path, delete_branch) do
    {handle, st} = new_handle(st, from)
    lease = Map.get(st.leases, path)
    st = drop_lease(st, path)
    st = %{st | orphans: MapSet.delete(st.orphans, path)}
    Dirty.forget(path)
    tip = st.tip
    to = st.checkout_timeout

    fun = fn ->
      with {:ok, _} <- Git.run(path, ["checkout", "-q", "-f", "--detach", tip], timeout: to),
           {:ok, _} <- Git.run(path, ["clean", "-ffdq", "-e", "/target"], timeout: to),
           do: :ok
    end

    branch = if delete_branch && lease, do: lease.branch
    {:reply, {:ok, handle}, run_free(st, fun, {:recycle_reset, path, branch, tip, handle})}
  end

  defp commit_call(st, from, path, message, paths) do
    {handle, st} = new_handle(st, from)

    fun = fn ->
      with {:ok, _} <- Git.run(path, ["add", "-u"], timeout: Polianka.Config.get(:repo_admin_ms)),
           {:ok, _} <-
             if(paths == [],
               do: {:ok, ""},
               else: Git.run(path, ["add", "--" | paths], timeout: Polianka.Config.get(:repo_admin_ms))
             ),
           {:ok, _} <-
             Git.run(path, ["commit", "-q", "--no-verify", "-m", message], timeout: Polianka.Config.get(:repo_admin_ms)) do
        Git.rev(path, "HEAD")
      end
    end

    {:reply, {:ok, handle}, run_free(st, fun, {:job, handle})}
  end

  defp land_call(st, from, branch) do
    {handle, st} = new_handle(st, from)
    {:reply, {:ok, handle}, enqueue(st, :high, fn -> land(st, branch) end, {:landed, handle})}
  end

  defp status(st) do
    %{
      repo: st.repo,
      main: st.main,
      tip: st.tip,
      ready: st.ready?,
      pool_dir: st.pool_dir,
      spares: st.spares,
      leases: Map.new(st.leases, fn {p, l} -> {p, Map.take(l, [:owner, :branch])} end),
      orphans: MapSet.to_list(st.orphans),
      pending_spawns: length(st.pending_spawns),
      serial_queued: :queue.len(elem(st.serial, 0)) + :queue.len(elem(st.serial, 1)),
      serial_running: st.serial_running != nil
    }
  end

  # ---------------------------------------------------------------- task results

  defp task_done(st, ref, result) do
    Process.demonitor(ref, [:flush])
    {tag, st} = pop_task(st, ref)
    result(tag, result, st)
  end

  defp task_crashed(st, ref, reason) do
    {tag, st} = pop_task(st, ref)
    Logger.error("worktrees #{st.repo}: task #{inspect(task_name(tag))} crashed: #{inspect(reason)}")
    result(tag, {:error, {:crashed, reason}}, st)
  end

  defp owner_down(st, mref) do
    case Enum.find(st.leases, fn {_, l} -> l.mref == mref end) do
      {path, _} ->
        Logger.info("worktrees: owner of #{path} exited; kept as orphan")
        %{st | leases: Map.delete(st.leases, path), orphans: MapSet.put(st.orphans, path)}

      nil ->
        st
    end
  end

  defp sync_slow(st, id) do
    case Map.pop(st.sync, id) do
      {nil, _} ->
        st

      {from, sync} ->
        {handle, st} = new_handle(%{st | sync: sync}, from)
        GenServer.reply(from, {:pending, handle})
        %{st | converted: Map.put(st.converted, id, handle)}
    end
  end

  defp poll(st) do
    if st.poll_ms > 0, do: Process.send_after(self(), :poll, st.poll_ms)
    ref = "refs/heads/" <> st.main
    st = run_free(st, fn -> Git.rev(st.repo, ref, timeout: 10_000) end, :tip)
    run_trees(st)
  end

  @doc false
  def task_name(tag) when is_tuple(tag) and tuple_size(tag) > 0, do: elem(tag, 0)
  def task_name(tag), do: tag

  defp result(:boot_list, {:ok, out}, st), do: boot_listed(st, out)
  defp result(:boot_list, err, st), do: boot_list_failed(st, err)
  defp result(:tip, {:ok, sha}, st) when sha != st.tip, do: maintain(%{st | tip: sha})
  defp result(:tip, _, st), do: st
  defp result(:trees, {:ok, out}, st), do: %{st | trees: Git.parse_worktrees(out)}
  defp result(:trees, err, st), do: trees_failed(st, err)
  # spare build: admin add done -> checkout outside the lane
  defp result({:spare_added, path, commit}, {:ok, _}, st), do: spare_checkout(st, path, commit)
  defp result({:spare_added, path, _}, err, st), do: spare_failed(st, "spare add", path, err)
  defp result({:spare_ready, path, commit}, {:ok, _}, st), do: spare_ready(st, path, commit)
  defp result({:spare_ready, path, _}, err, st), do: spare_failed(st, "spare checkout", path, err)
  defp result({:spawn_moved, spare, req}, res, st), do: spawn_moved(st, spare, req, res)
  defp result({:fresh_added, req}, {:ok, _}, st), do: fresh_checkout(st, req)
  defp result({:fresh_added, req}, err, st), do: reply_req(st, req, {:error, err})
  defp result({:fresh_ready, req}, res, st), do: fresh_ready(st, req, res)
  defp result({:refreshed, path, commit}, res, st), do: refreshed(st, path, commit, res)

  defp result({:recycle_reset, path, branch, commit, handle}, res, st),
    do: recycle_reset(st, path, branch, commit, handle, res)

  defp result({:recycled, spare, commit, handle}, res, st), do: recycled(st, spare, commit, handle, res)
  defp result({:landed, handle}, res, st), do: landed(st, handle, res)
  defp result({:trash_moved, trash}, _, st), do: run_free(st, fn -> File.rm_rf(trash) end, :trash_removed)

  defp result(:trash_removed, _, st),
    do:
      enqueue(
        st,
        :low,
        fn -> Git.run(st.repo, ["worktree", "prune"], timeout: Polianka.Config.get(:repo_admin_ms)) end,
        :ignore
      )

  defp result({:job, handle}, res, st), do: finish(st, handle, res)
  defp result(:ignore, _, st), do: st

  defp boot_listed(st, out) do
    spares =
      for {path, head} <- parse_worktrees(out), String.starts_with?(path, st.pool_dir <> "/spare-"), into: %{} do
        if File.exists?(path <> ".ready"),
          do: {path, %{state: :ready, commit: head}},
          else: {path, %{state: :broken, commit: head}}
      end

    {broken, good} = Enum.split_with(spares, fn {_, s} -> s.state == :broken end)
    st = %{st | spares: Map.new(good), ready?: true, trees: Git.parse_worktrees(out)}
    st = Enum.reduce(broken, st, fn {p, _}, st -> trash(st, p) end)
    maintain(st)
  end

  defp boot_list_failed(st, err) do
    Logger.error("worktrees #{st.repo}: worktree list failed: #{inspect(err)}")
    maintain(%{st | ready?: true})
  end

  defp trees_failed(st, err) do
    Logger.error("worktrees #{st.repo}: tree list failed, keeping the last one: #{inspect(err)}")
    st
  end

  defp spare_checkout(st, path, commit) do
    w = st.workers
    to = st.checkout_timeout

    fun = fn ->
      Git.run(
        path,
        ["-c", "checkout.workers=#{w}", "-c", "checkout.thresholdForParallelism=100", "reset", "-q", "--hard", commit],
        timeout: to
      )
    end

    run_free(st, fun, {:spare_ready, path, commit})
  end

  defp spare_failed(st, what, path, err) do
    Logger.error("worktrees: #{what} #{path} failed: #{inspect(err)}")
    trash(%{st | spares: Map.delete(st.spares, path)}, path)
  end

  defp spare_ready(st, path, commit) do
    Raw.write!(:marker, path <> ".ready", commit)
    st = put_in(st.spares[path], %{state: :ready, commit: commit})
    st |> serve_pending(path) |> maintain()
  end

  defp spawn_moved(st, spare, req, res) do
    st = %{st | spares: Map.delete(st.spares, spare)}

    case res do
      :ok ->
        File.rm(spare <> ".ready")
        st = lease(st, req.dest, req.owner, req.branch, req.commit)
        info = %{path: req.dest, branch: req.branch, commit: req.commit, from_spare: true}
        st |> reply_req(req, {:ok, info}) |> maintain()

      err ->
        Logger.error("worktrees: spawn from spare #{spare} failed: #{inspect(err)}")
        # spare state unknown: drop it (and the dest if the move happened)
        st = if File.exists?(spare), do: trash(st, spare), else: st
        st |> abandon_spawn(req) |> reply_req(req, {:error, err}) |> maintain()
    end
  end

  defp fresh_checkout(st, req) do
    w = st.workers
    to = st.checkout_timeout

    fun = fn ->
      Git.run(
        req.dest,
        ["-c", "checkout.workers=#{w}", "-c", "checkout.thresholdForParallelism=100", "reset", "-q", "--hard"],
        timeout: to
      )
    end

    run_free(st, fun, {:fresh_ready, req})
  end

  defp fresh_ready(st, req, res) do
    case res do
      {:ok, _} ->
        st = lease(st, req.dest, req.owner, req.branch, req.commit)
        reply_req(st, req, {:ok, %{path: req.dest, branch: req.branch, commit: req.commit, from_spare: false}})

      err ->
        st |> abandon_spawn(req, req.branch) |> reply_req(req, {:error, err})
    end
  end

  defp refreshed(st, path, commit, res) do
    case res do
      {:ok, _} ->
        Raw.write!(:marker, path <> ".ready", commit)
        st = put_in(st.spares[path], %{state: :ready, commit: commit})
        st |> serve_pending(path) |> maintain()

      err ->
        Logger.error("worktrees: refresh #{path} failed: #{inspect(err)}")
        trash(%{st | spares: Map.delete(st.spares, path)}, path)
    end
  end

  defp recycle_reset(st, path, branch, commit, handle, res) do
    if res == :ok and map_size(st.spares) < st.cap and commit == st.tip do
      {spare, st} = spare_path(st)
      st = put_in(st.spares[spare], %{state: :building, commit: commit})

      fun = fn ->
        with {:ok, _} <-
               Git.run(st.repo, ["worktree", "move", path, spare], timeout: Polianka.Config.get(:repo_admin_ms)) do
          if branch, do: Git.run(st.repo, ["branch", "-D", branch], timeout: Polianka.Config.get(:repo_admin_ms))
          Raw.write!(:marker, spare <> ".ready", commit)
          :ok
        end
      end

      enqueue(st, :low, fun, {:recycled, spare, commit, handle})
    else
      st =
        if branch,
          do:
            enqueue(
              st,
              :low,
              fn -> Git.run(st.repo, ["branch", "-D", branch], timeout: Polianka.Config.get(:repo_admin_ms)) end,
              :ignore
            ),
          else: st

      st |> trash(path) |> finish(handle, {:ok, :removed})
    end
  end

  defp recycled(st, spare, commit, handle, res) do
    case res do
      :ok ->
        st = put_in(st.spares[spare], %{state: :ready, commit: commit})
        st |> finish(handle, {:ok, :pooled}) |> serve_pending(spare) |> maintain()

      err ->
        %{st | spares: Map.delete(st.spares, spare)} |> finish(handle, {:error, err})
    end
  end

  defp landed(st, handle, res) do
    st = finish(st, handle, res)

    case res do
      {:ok, sha} -> maintain(%{st | tip: sha})
      _ -> st
    end
  end

  # ---------------------------------------------------------------- pool logic

  defp ready_spare(st, commit) do
    Enum.find_value(st.spares, fn {p, s} -> if s.state == :ready and s.commit == commit, do: p end)
  end

  defp any_ready_spare(st), do: Enum.find_value(st.spares, fn {p, s} -> if s.state == :ready, do: p end)

  defp upcoming_spare?(st, commit) do
    taken = length(Enum.filter(st.pending_spawns, &(&1.commit == commit)))
    upcoming = Enum.count(st.spares, fn {_, s} -> s.state in [:building, :refreshing] and s.commit == commit end)
    upcoming > taken
  end

  defp serve_pending(st, spare) do
    s = st.spares[spare]

    case Enum.split_with(st.pending_spawns, &(&1.commit == s.commit)) do
      {[req | rest], others} ->
        st = %{st | pending_spawns: rest ++ others}

        if File.exists?(req.dest) do
          reply_req(st, req, {:error, :dest_exists})
        else
          st = put_in(st.spares[spare].state, :taken)
          st |> enqueue(:high, take_spare_fun(st, spare, req), {:spawn_moved, spare, req}) |> maintain()
        end

      {[], _} ->
        st
    end
  end

  defp maintain(%{ready?: false} = st), do: st

  defp maintain(st) do
    st = refresh_spares(st)
    live = Enum.count(st.spares, fn {_, s} -> s.state != :taken end)
    need = min(st.target - live, st.cap - map_size(st.spares))
    if need > 0, do: add_spares(st, need), else: st
  end

  # move ready spares forward
  defp refresh_spares(st) do
    Enum.reduce(st.spares, st, fn
      {path, %{state: :ready, commit: c}}, st when c != st.tip ->
        tip = st.tip
        to = st.checkout_timeout
        File.rm(path <> ".ready")
        st = put_in(st.spares[path], %{state: :refreshing, commit: tip})

        run_free(
          st,
          fn -> Git.run(path, ["checkout", "-q", "-f", "--detach", tip], timeout: to) end,
          {:refreshed, path, tip}
        )

      _, st ->
        st
    end)
  end

  defp add_spares(st, need) do
    Enum.reduce(1..need, st, fn _, st ->
      {spare, st} = spare_path(st)
      tip = st.tip
      st = put_in(st.spares[spare], %{state: :building, commit: tip})

      fun = fn ->
        Git.run(st.repo, ["worktree", "add", "-q", "--detach", "--no-checkout", spare, tip],
          timeout: Polianka.Config.get(:repo_admin_ms)
        )
      end

      enqueue(st, :low, fun, {:spare_added, spare, tip})
    end)
  end

  defp take_spare_fun(st, spare, req) do
    repo = st.repo
    to = st.checkout_timeout

    fn ->
      File.mkdir_p!(Path.dirname(req.dest))

      with {:ok, _} <-
             Git.run(repo, ["worktree", "move", spare, req.dest], timeout: Polianka.Config.get(:repo_admin_ms)),
           {:ok, _} <- Git.run(repo, ["branch", req.branch, req.commit], timeout: Polianka.Config.get(:repo_admin_ms)) do
        # the branch is ours from here on: a later failure takes it back so a retry can reuse the name
        case finish_moved(req, to) do
          :ok ->
            :ok

          err ->
            drop_branch(repo, req.branch)
            err
        end
      end
    end
  end

  defp finish_moved(req, to) do
    with {:ok, _} <-
           Git.run(req.dest, ["symbolic-ref", "HEAD", "refs/heads/" <> req.branch],
             timeout: Polianka.Config.get(:repo_admin_ms)
           ),
         {:ok, _} <-
           if(req[:reset], do: Git.run(req.dest, ["reset", "-q", "--hard", req.commit], timeout: to), else: {:ok, ""}) do
      :ok
    end
  end

  defp fresh_add(st, req) do
    File.mkdir_p!(Path.dirname(req.dest))

    Git.run(st.repo, ["worktree", "add", "-q", "--no-checkout", "-b", req.branch, req.dest, req.commit],
      timeout: Polianka.Config.get(:repo_admin_ms)
    )
  end

  defp land(st, branch) do
    repo = st.repo
    main = "refs/heads/" <> st.main

    with {:ok, new} <- Git.rev(repo, "refs/heads/" <> branch, timeout: Polianka.Config.get(:repo_admin_ms)),
         {:ok, old} <- Git.rev(repo, main, timeout: Polianka.Config.get(:repo_admin_ms)),
         {:ok, true} <-
           Git.test(repo, ["merge-base", "--is-ancestor", old, new], timeout: Polianka.Config.get(:repo_admin_ms)),
         {:ok, list} <- Git.run(repo, ["worktree", "list", "--porcelain"], timeout: Polianka.Config.get(:repo_admin_ms)) do
      case Enum.find(parse_worktree_branches(list), fn {_, b} -> b == main end) do
        {wt, _} ->
          with {:ok, _} <- Git.run(wt, ["merge", "--ff-only", "-q", new], timeout: st.checkout_timeout), do: {:ok, new}

        nil ->
          with {:ok, _} <- Git.run(repo, ["update-ref", main, new, old], timeout: Polianka.Config.get(:repo_admin_ms)),
               do: {:ok, new}
      end
    else
      {:ok, false} -> {:error, :not_fast_forward}
      e -> e
    end
  end

  # Remove a worktree without holding the lane during the (possibly huge, target/) delete:
  # lane: move it aside; outside: rm -rf; lane: prune.
  defp trash(st, path, branch \\ nil) do
    File.rm(path <> ".ready")
    repo = st.repo
    trash = Path.join(st.pool_dir, "trash-#{System.unique_integer([:positive])}")

    fun = fn ->
      case Git.run(repo, ["worktree", "move", "--force", "--force", path, trash],
             timeout: Polianka.Config.get(:repo_admin_ms)
           ) do
        {:ok, _} -> :ok
        _ -> if File.exists?(path), do: Raw.rename(:workfile, path, trash), else: :ok
      end
      |> tap(fn _ -> drop_branch(repo, branch) end)
    end

    enqueue(st, :low, fun, {:trash_moved, trash})
  end

  # a failed spawn leaves its half-made tree and branch behind, which would turn every retry
  # into :dest_exists / "branch already exists"
  defp drop_branch(_repo, nil), do: :ok

  defp drop_branch(repo, branch),
    do: Git.run(repo, ["update-ref", "-d", "refs/heads/" <> branch], timeout: Polianka.Config.get(:repo_admin_ms))

  # branch: only passed when this spawn certainly created the branch itself
  defp abandon_spawn(st, req, branch \\ nil) do
    if File.exists?(req.dest) and not is_map_key(st.leases, req.dest),
      do: trash(st, req.dest, branch),
      else: st
  end

  # ---------------------------------------------------------------- plumbing

  defp spare_path(st) do
    n = st.seq + 1
    {Path.join(st.pool_dir, "spare-#{System.os_time(:millisecond)}-#{n}"), %{st | seq: n}}
  end

  defp lease(st, path, owner, branch, commit) do
    mref = Process.monitor(owner)
    put_in(st.leases[path], %{owner: owner, mref: mref, branch: branch, commit: commit})
  end

  defp drop_lease(st, path) do
    case Map.pop(st.leases, path) do
      {nil, _} -> st
      {l, leases} -> Process.demonitor(l.mref, [:flush]) && %{st | leases: leases}
    end
  end

  defp new_handle(st, {pid, _}) do
    h = "wt-" <> Integer.to_string(System.unique_integer([:positive]))
    {h, put_in(st.notify[h], pid)}
  end

  # Register a caller waiting synchronously on a spare take. After sync_ms the lane is judged
  # busy (git on a slow disk, other jobs ahead) and the caller gets {:pending, handle} to await.
  defp sync_req(st, %{from: from} = req) do
    # a process started before these fields existed (hot code load keeps its old state) gets them here
    st = Map.merge(%{sync: %{}, converted: %{}, sync_ms: 5_000}, st)
    id = System.unique_integer([:positive])
    if st.sync_ms > 0, do: Process.send_after(self(), {:sync_slow, id}, st.sync_ms)
    {Map.put(req, :id, id), %{st | sync: Map.put(st.sync, id, from)}}
  end

  defp reply_req(st, %{id: id}, res) when is_map_key(st.converted, id) do
    {handle, converted} = Map.pop(st.converted, id)
    finish(%{st | converted: converted}, handle, res)
  end

  defp reply_req(st, %{id: id, from: from}, res) when from != nil do
    GenServer.reply(from, res)
    %{st | sync: Map.delete(st.sync, id)}
  end

  defp reply_req(st, %{from: from}, res) when from != nil, do: GenServer.reply(from, res) && st
  defp reply_req(st, %{handle: h}, res), do: finish(st, h, res)

  defp finish(st, handle, res) do
    {waiters, waiting} = Map.pop(st.waiters, handle, [])
    Enum.each(waiters, &GenServer.reply(&1, res))
    {pid, notify} = Map.pop(st.notify, handle)
    if pid, do: send(pid, {:worktrees_done, handle, res})
    order = :queue.in(handle, st.done_order)

    {order, done} =
      if :queue.len(order) > @done_keep do
        {{:value, old}, order} = :queue.out(order)
        {order, Map.delete(st.done, old)}
      else
        {order, st.done}
      end

    %{st | waiters: waiting, notify: notify, done: Map.put(done, handle, res), done_order: order}
  end

  defp enqueue(st, prio, fun, tag) do
    {hi, lo} = st.serial
    serial = if prio == :high, do: {:queue.in({fun, tag}, hi), lo}, else: {hi, :queue.in({fun, tag}, lo)}
    next_serial(%{st | serial: serial})
  end

  defp next_serial(%{serial_running: r} = st) when r != nil, do: st

  defp next_serial(st) do
    {hi, lo} = st.serial

    case {:queue.out(hi), :queue.out(lo)} do
      {{{:value, job}, hi}, _} -> start_serial(%{st | serial: {hi, lo}}, job)
      {_, {{:value, job}, lo}} -> start_serial(%{st | serial: {hi, lo}}, job)
      _ -> st
    end
  end

  defp start_serial(st, {fun, tag}) do
    t = Task.Supervisor.async_nolink(Polianka.Worktrees.Tasks, fun)
    %{st | serial_running: t.ref, tasks: Map.put(st.tasks, t.ref, tag)}
  end

  # one `git worktree list` per refresh, read by the list op from the cache (never git per tree)
  defp run_trees(st) do
    run_free(
      st,
      fn -> Git.run(st.repo, ["worktree", "list", "--porcelain"], timeout: Polianka.Config.get(:repo_admin_ms)) end,
      :trees
    )
  end

  defp run_free(st, fun, tag) do
    t = Task.Supervisor.async_nolink(Polianka.Worktrees.Tasks, fun)
    %{st | tasks: Map.put(st.tasks, t.ref, tag)}
  end

  defp pop_task(st, ref) do
    {tag, tasks} = Map.pop(st.tasks, ref)
    st = %{st | tasks: tasks}
    st = if st.serial_running == ref, do: next_serial(%{st | serial_running: nil}), else: st
    {tag, st}
  end

  defp parse_worktrees(out) do
    for block <- String.split(out, "\n\n", trim: true),
        lines = String.split(block, "\n", trim: true),
        "worktree " <> path <- Enum.take(lines, 1) do
      head = Enum.find_value(lines, fn l -> with "HEAD " <> h <- l, do: h, else: (_ -> nil) end)
      {path, head}
    end
  end

  defp parse_worktree_branches(out) do
    for block <- String.split(out, "\n\n", trim: true),
        lines = String.split(block, "\n", trim: true),
        "worktree " <> path <- Enum.take(lines, 1) do
      {path, Enum.find_value(lines, fn l -> with "branch " <> b <- l, do: b, else: (_ -> nil) end)}
    end
  end
end
