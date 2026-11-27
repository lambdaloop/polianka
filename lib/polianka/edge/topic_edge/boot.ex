defmodule Polianka.Edge.TopicEdge.Boot do
  @moduledoc """
  The start of a topic edge's sessions (step 10). `Node.Boot` (which ran the node-wide effort migrations first) asks
  every edge with session rows to `await/2` its boot: finish the completions a restart cut short, start the topic's root (at most `@boot_roots` at once),
  then, once no root is still starting, reattach the live sessions and relaunch the half-spawned ones. The caller
  gets its reply when that is done; `recover/1` is the short form for an edge that crashed and restarted while the
  node kept running (the sessions stay attached, only its root and hosts died with it).
  """
  require Logger
  alias Polianka.Edge.Runtime.{Launch, Models, Roots, Sessions}
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Ops

  @live ~w(starting live)
  @boot_roots 4
  @boot_tries 3

  @doc false
  def await(%{booted: true} = st, _from), do: {:reply, :ok, st}
  def await(%{boot_waiters: [_ | _]} = st, from), do: {:noreply, %{st | boot_waiters: [from | st.boot_waiters]}}
  def await(st, from), do: {:noreply, start(%{st | boot_waiters: [from]})}

  @doc """
  The edge restarted while its boot was under way (a crash before `settle/1`): boot again, with nobody waiting. The
  `:resumed` marker keeps a later `await/2` from starting a second boot and is not replied to.
  """
  def resume(st), do: start(%{st | boot_waiters: [:resumed]})

  @doc """
  Did an earlier incarnation of this topic's edge start its boot without settling it? At most `@boot_tries` starts in
  all, so a boot that crashes the same way every time does not restart forever.
  """
  def interrupted?(st) do
    tries = mget(st.mirror, {:booting, st.topic})
    is_integer(tries) and tries < @boot_tries and mget(st.mirror, {:booted, st.topic}) != true
  end

  defp start(st) do
    # per incarnation: a crash before `settle/1` finds this flag and `resume/1`s
    mput(st.mirror, {:booting, st.topic}, (mget(st.mirror, {:booting, st.topic}) || 0) + 1)

    st = Enum.reduce(for({id, %{"completing" => %{}}} <- trows(st), do: id), st, &Sessions.finalize_pending(&2, &1))
    # roots first: reattached managers and children get the composed root prompt
    # at most @boot_roots topic roots start at once; the rest wait in st.boot_roots until a slot frees
    boot_children(%{st | boot_roots: Enum.filter(live(st), &(&1["role"] in ["manager", "root"]))})
  end

  defp live(st), do: trows(st) |> Map.values() |> Enum.filter(&(&1["status"] in @live)) |> Enum.sort_by(& &1["id"])

  @doc "The edge crashed and restarted: start the topic's root (and with it the hosts) again."
  def recover(st),
    do:
      Enum.reduce(live(st), st, fn s, st ->
        if s["role"] in ["manager", "root"], do: Roots.ensure_root(st, s), else: st
      end)

  # reattach the live sessions and relaunch the half-spawned ones, once no topic root is still starting
  # (with the async-io flag off the roots are already up here)
  @doc false
  def boot_children(st) do
    st = boot_roots(st)

    if st.boot_roots != [] or roots_starting?(st) do
      Process.send_after(self(), {:io_boot}, 25)
      st
    else
      {ready, half} = Enum.split_with(live(st), &is_binary(&1["cwd"]))
      boot_reattach(st, ready, mget(st.mirror, :off_once) || MapSet.new())
      Enum.each(ready, &Roots.attached(st, &1))
      boot_tmp_sweep(st)
      # a spawn that never got its cwd: run it again (idempotent on the session id)
      # (one that never ran a turn still gets its task card as its first prompt)
      half |> Enum.reduce(st, fn s, st -> Launch.launch(st, s, Sessions.kickoff?(s)) end) |> settle()
    end
  end

  defp settle(st) do
    for {_, _} = w <- st.boot_waiters, do: GenServer.reply(w, :ok)
    mput(st.mirror, {:booted, st.topic}, true)
    %{st | booted: true, boot_waiters: []}
  end

  defp roots_starting?(st), do: Enum.any?(Map.keys(st.io), &match?({:root, _}, &1))

  defp boot_roots(st) do
    running = Enum.count(Map.keys(st.io), &match?({:root, _}, &1))
    {now, later} = Enum.split(st.boot_roots, max(@boot_roots - running, 0))
    st = Enum.reduce(now, %{st | boot_roots: later}, &Roots.ensure_root(&2, &1))
    # roots that started inline (flag off) took no slot: the rest follow at once
    if later != [] and now != [] and not roots_starting?(st), do: boot_roots(st), else: st
  end

  defp boot_reattach(_st, [], _once_off), do: :ok

  defp boot_reattach(st, ready, once_off) do
    o = st.o
    boot = Keyword.merge([start: start_fun(o), edge: o[:edge]], o[:boot_opts] || [])

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      # prompts (root view call + prompt files) are built here, off the runtime process
      specs = Enum.map(ready, &Launch.with_prompt(Launch.session_opts(st, &1), st, &1))
      r = Polianka.Session.Boot.reattach(specs, boot)
      Logger.info("edge runtime: reattached #{length(r.started)} sessions")
      # a reattached jcode keeps the effort it had (its own default may be low): the planned effort is sent again
      ready
      |> Task.async_stream(&Models.replay_effort(st, &1, MapSet.member?(once_off, &1["id"])),
        max_concurrency: 5,
        timeout: 60_000,
        on_timeout: :kill_task,
        ordered: false
      )
      |> Stream.run()
    end)
  end
end
