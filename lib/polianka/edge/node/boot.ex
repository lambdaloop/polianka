defmodule Polianka.Edge.Node.Boot do
  @moduledoc """
  Brings the node's topics up at start (step 10). `start_link/1` first runs the node-wide effort migrations (once per
  runtime root, over every row), then starts one `TopicEdge` per topic that has session rows, so the node is
  supervised and answers before it returns; the edges then boot in a task: each recovers its own sessions
  (finalize, root and hosts, reattach). At most 4 topics boot at a time (`@boot_roots`), so a node with many managers
  does not start every root together; a topic counts as booted when its edge settled past the root start
  (`TopicEdge.await_boot/2`). Transient: the task ends when every topic is up.
  """
  alias Polianka.Edge.Node.Env
  alias Polianka.Edge.Router
  alias Polianka.Edge.Runtime.{Mirror, Models, Parked}
  alias Polianka.Edge.{SessionTable, TopicEdge}

  @boot_roots 4
  @settle_ms 120_000
  @legacy ["pending_extra", "after_restart", "held"]

  def child_spec(arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, restart: :transient, type: :worker}

  def start_link({inst, _opts}) do
    pids = prepare(inst)
    :proc_lib.start_link(__MODULE__, :init_run, [inst, pids])
  end

  @doc false
  def init_run(inst, pids) do
    :proc_lib.init_ack({:ok, self()})
    run(inst, pids)
  end

  # node-wide, before any edge boots: the once-only effort migrations and one edge per topic with rows
  defp prepare(inst) do
    st = Env.base_st(inst) |> Models.migrate_legacy_effort()
    Mirror.mput(st.mirror, :off_once, Models.off_once_ids(st))
    park_legacy(st)

    for topic <- topics(inst), {:ok, pid} <- [Router.edge(inst, {:topic, topic})], do: pid
  end

  # rows written before step 06 still carry the text lists: they go into the session's command queue, in the old order
  defp park_legacy(st) do
    for {sid, r} <- SessionTable.all(st.stab), lists = legacy_texts(r), lists != [] do
      Enum.each(lists, &Parked.park(st, sid, &1))
      SessionTable.update(st.stab_pid, st.stab, sid, &Map.drop(&1, @legacy))
    end

    :ok
  end

  defp legacy_texts(r) do
    for(k <- @legacy, h <- r[k] || [], do: if(is_map(h), do: h["text"], else: h))
  end

  defp topics(inst) do
    inst
    |> SessionTable.table_for()
    |> SessionTable.all()
    |> Enum.map(fn {_, r} -> r["topic"] || "" end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "Boot the edges `pids`; `:ok` when all settled (or gave up after `#{@settle_ms}` ms)."
  @spec run(atom, [pid]) :: :ok
  def run(_inst, pids) do
    pids
    |> Task.async_stream(&boot_one/1,
      max_concurrency: @boot_roots,
      timeout: @settle_ms + 5_000,
      on_timeout: :kill_task,
      ordered: false
    )
    |> Stream.run()
  end

  defp boot_one(pid) do
    TopicEdge.await_boot(pid, @settle_ms)
  catch
    :exit, _ -> :ok
  end
end
