defmodule Polianka.Edge.Node do
  @moduledoc """
  The edge of one node (step 10), the successor of the single `Edge.Runtime` process: a supervisor registered under
  the instance name (default `Polianka.Edge.Runtime`), `rest_for_one`:

    * `Node.Env`        the runtime.db handle, start options, mirror ETS table and the full autonomy map
    * `SessionTable`    single writer of session rows (ETS + debounced db flush)
    * `Node.Topics`     DynamicSupervisor of one `TopicSup` per topic: `TopicEdge` (the topic's serialized state:
                        roots, hosts, autonomy, settings, held inputs, io jobs), its `Root.Server` and `Hosts`
    * `Node.Tick`       30 s probe: sends every topic edge a look, runs the node-wide build and ghost probes
    * `Node.Boot`       at start, brings every topic's edge up (reattach), at most 4 roots starting at once

  A topic never calls another topic: messages go through `Edge.Router`. `Edge.Runtime` is only the facade over this.
  A change of this tree or of the state a topic edge holds needs a node restart (the old single process cannot be
  hot-loaded into it): `migrate_old_state/1` shows how its state maps onto the new processes.
  """
  use Supervisor
  alias Polianka.Edge.Node.{Boot, Env, Tick, Topics}
  alias Polianka.Edge.{Runtime, SessionTable}

  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, Runtime), start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  def start_link(opts) do
    inst = Keyword.get(opts, :name, Runtime)
    Supervisor.start_link(__MODULE__, {inst, opts}, name: inst)
  end

  @impl true
  def init({inst, opts}) do
    boot = if Keyword.get(opts, :boot, true), do: [{Boot, {inst, opts}}], else: []

    children =
      [
        {Env, {inst, opts}},
        Supervisor.child_spec({SessionTable, inst: inst}, restart: :permanent, shutdown: 30_000),
        Topics.child_spec(inst),
        Supervisor.child_spec({Tick, {inst, opts}}, [])
      ] ++ boot

    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 10, max_seconds: 60)
  end

  @doc """
  What the pre-step-10 `Edge.Runtime` state (vsn 7) held, as the new processes' initial data: rows go to the
  session table, `autonomy` to `Node.Env`, everything topic-bound (`roots`, `hosts`, `topic_settings`, `mgr_relaunch`,
  `root_down`, ...) to the edge of that topic. Used by a node restart that finds a snapshot of the old state; a
  running old process cannot be code-changed into this tree.
  """
  @spec migrate_old_state(map) :: %{rows: map, autonomy: map, topics: %{String.t() => map}}
  def migrate_old_state(old) when is_map(old) do
    rows = Map.get(old, :sessions) || %{}
    old = Polianka.Edge.TopicEdge.State.migrate(old)
    topic_keys = [:roots, :hosts, :root_fails, :host_fails, :mgr_relaunch, :topic_settings, :root_down, :root_slow]

    topics =
      for key <- topic_keys, {t, v} <- Map.get(old, key) || %{}, reduce: %{} do
        acc -> Map.update(acc, t, %{key => v}, &Map.put(&1, key, v))
      end

    %{rows: rows, autonomy: old.autonomy, topics: topics}
  end
end
