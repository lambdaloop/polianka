defmodule Polianka.Edge.TopicEdge.Boot do
  @moduledoc """
  The start of a topic edge's sessions (step 10). `Node.Boot` (which ran the node-wide effort migrations first) asks
  every edge with session rows to `await/2` its boot: finish the completions a restart cut short, start the topic's root (at most `@boot_roots` at once),
  then, once no root is still starting, reattach the live sessions and relaunch the half-spawned ones. The caller
  gets its reply when that is done; `recover/1` is the short form for an edge that crashed and restarted while the
  node kept running (the sessions stay attached, only its root and hosts died with it).
  """
  require Logger
  alias Polianka.Edge.Runtime.{Launch, Lease, Models, Roots, Sessions}
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Ops

  @live ~w(starting live)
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
    if Polianka.Edge.Runtime.Lease.attached?(st) do
      start_attached(st)
    else
      # nothing starts while the topic's jcode is not attached: the waiters are answered, the boot waits for attached/1
      for {_, _} = w <- st.boot_waiters, do: GenServer.reply(w, :ok)
      %{st | boot_waiters: [], unattached_boot: true}
    end
  end

  defp start_attached(st) do
    # per incarnation: a crash before `settle/1` finds this flag and `resume/1`s
    mput(st.mirror, {:booting, st.topic}, (mget(st.mirror, {:booting, st.topic}) || 0) + 1)
    # the edge incarnation that began this boot: an attach after a lapse mid-boot resumes it without counting a new try
    mput(st.mirror, {:boot_pid, st.topic}, self())

    st = Enum.reduce(for({id, %{"completing" => %{}}} <- trows(st), do: id), st, &Sessions.finalize_pending(&2, &1))
    # roots first: reattached managers and children get the composed root prompt
    # at most BootSlots.cap() topic roots start at once across the node; the rest wait in st.boot_roots for a slot
    boot_children(%{st | boot_roots: Enum.filter(live(st), &(&1["role"] in ["manager", "root"]))})
  end

  defp live(st), do: trows(st) |> Map.values() |> Enum.filter(&(&1["status"] in @live)) |> Enum.sort_by(& &1["id"])

  @doc "The edge crashed and restarted: start the topic's root (and with it the hosts) again."
  def recover(st) do
    st =
      Enum.reduce(live(st), st, fn s, st ->
        if s["role"] in ["manager", "root"], do: Roots.ensure_root(st, s), else: st
      end)

    replay_intents(st)
    st
  end

  # answered access cards whose grant never reached the root (the topic was detached or the edge restarted): applied now.
  # Off the edge process: it reads the intent store and each replay waits for a live root.
  defp replay_intents(st) do
    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      case Polianka.Edge.Runtime.Answers.replay_intents(st) do
        0 -> :ok
        n -> Logger.warning("edge runtime: replayed #{n} unapplied access answers for topic #{inspect(st.topic)}")
      end
    end)
  end

  @doc "The topic's jcode attached: the boot that waited for it runs now, or a booted topic gets its roots back."
  def attached(st) do
    cond do
      st.unattached_boot and mget(st.mirror, {:boot_pid, st.topic}) == self() ->
        boot_children(%{st | unattached_boot: false})

      st.unattached_boot ->
        start(%{st | unattached_boot: false})

      st.booted ->
        recover(st)

      true ->
        st
    end
  end

  # reattach the live sessions and relaunch the half-spawned ones, once no topic root is still starting
  # (with the async-io flag off the roots are already up here)
  @doc false
  def boot_children(st) do
    # a lapse mid-boot stops the boot's ticks: nothing starts until the attach resumes it (attached/1)
    if Lease.attached?(st), do: boot_children_attached(st), else: %{st | unattached_boot: true}
  end

  defp boot_children_attached(st) do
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
    replay_intents(st)
    for {_, _} = w <- st.boot_waiters, do: GenServer.reply(w, :ok)
    mput(st.mirror, {:booted, st.topic}, true)
    %{st | booted: true, boot_waiters: []}
  end

  defp roots_starting?(st), do: Enum.any?(Map.keys(st.io), &match?({:root, _}, &1))

  # a root takes a node-wide slot (BootSlots) from its start until Roots.io_finished/4; without a slot it waits in
  # st.boot_roots, and the boot's 25 ms tick tries again
  defp boot_roots(%{boot_roots: []} = st), do: st

  defp boot_roots(%{boot_roots: [s | later]} = st) do
    case Polianka.Edge.Runtime.BootSlots.acquire(st) do
      :full ->
        st

      :ok ->
        st = Roots.ensure_root(%{st | boot_roots: later}, s)
        # a root that started inline (flag off), or was already up, holds no slot past this call
        unless Map.has_key?(st.io, {:root, s["topic"]}), do: Polianka.Edge.Runtime.BootSlots.release(st)
        boot_roots(st)
    end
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
