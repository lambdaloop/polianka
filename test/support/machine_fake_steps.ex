defmodule Polianka.Machine.FakeSteps do
  @moduledoc """
  Test world for the machine agent (records lane A): a `Polianka.Machine.Steps` implementation over an agent.
  Put `steps: Polianka.Machine.FakeSteps, fake: pid` in the agent state. The world:

    * releases: `current`, `running`, `installed` (a set), `trial` / `install` results by version
      (`:ok` or `{:error, why}`), `follow` (`:restart` restarts onto the version at once, `:busy`, `{:error, w}`);
    * nodes: `nodes[topic] = %{up, busy, lease}`, `start[topic]` a list of results consumed per start
      (`:ok` brings the node up, `{:error, code, why}`, `{:crash, result}` acts as `result` then raises before
      returning it; empty list means `:ok`);
    * `calls`: every action, oldest first, as `{action, arg}`; `max_up`: most nodes up at once per topic;
    * `faults`: a list of `{action, :before | :after}` (action also `:read`); the first match raises once, so a test
      can crash a pass at each point between the stored step and the action and after it.
  """

  @behaviour Polianka.Machine.Steps

  def new(world \\ %{}) do
    base = %{
      current: nil,
      running: nil,
      installed: MapSet.new(),
      install: %{},
      trial: %{},
      follow: :restart,
      nodes: %{},
      start: %{},
      calls: [],
      starts_in_flight: %{},
      max_in_flight: 0,
      faults: []
    }

    {:ok, pid} = Agent.start(fn -> Map.merge(base, world) end)
    pid
  end

  def get(pid, key), do: Agent.get(pid, &Map.get(&1, key))
  def put(pid, key, val), do: Agent.update(pid, &Map.put(&1, key, val))
  def update(pid, fun), do: Agent.update(pid, fun)
  def calls(pid), do: pid |> get(:calls) |> Enum.reverse()
  def calls(pid, action), do: for({^action, a} <- calls(pid), do: a)

  def node(pid, topic, fields),
    do: update(pid, fn w -> put_in(w.nodes[topic], Map.merge(node0(w, topic), Map.new(fields))) end)

  defp call(st, action, arg) do
    fault(st, action, :before)
    Agent.update(st.fake, &%{&1 | calls: [{action, arg} | &1.calls]})
  end

  @doc "Raise once if `{action, phase}` is in the world's `faults`."
  def fault(st, action, phase) do
    hit =
      Agent.get_and_update(st.fake, fn w ->
        if {action, phase} in w.faults,
          do: {true, %{w | faults: List.delete(w.faults, {action, phase})}},
          else: {false, w}
      end)

    if hit, do: raise("injected crash #{action} #{phase}")
  end

  defp node0(w, topic), do: Map.get(w.nodes, topic, %{up: false, busy: false, lease: false})

  @impl true
  def current(st) do
    fault(st, :read, :before)
    get(st.fake, :current)
  end

  @impl true
  def running(st), do: get(st.fake, :running)
  @impl true
  def installed?(st, v), do: MapSet.member?(get(st.fake, :installed), v)

  @impl true
  def install(st, v, _data) do
    call(st, :install, v)

    case Map.get(get(st.fake, :install), v, :ok) do
      :ok ->
        update(st.fake, &%{&1 | installed: MapSet.put(&1.installed, v)})
        after_(st, :install)

      err ->
        err
    end
  end

  @impl true
  def trial(st, v) do
    call(st, :trial, v)
    Map.get(get(st.fake, :trial), v, :ok)
  end

  @impl true
  def commit(st, v) do
    call(st, :commit, v)
    put(st.fake, :current, v)
    after_(st, :commit)
  end

  @impl true
  def follow(st, v) do
    case get(st.fake, :follow) do
      :restart ->
        call(st, :follow, v)
        put(st.fake, :running, v)
        :restarting

      :stuck ->
        call(st, :follow, v)
        :restarting

      other ->
        other
    end
  end

  @impl true
  def status(st, topic) do
    fault(st, :read, :before)
    Agent.get(st.fake, &node0(&1, topic))
  end

  @impl true
  def topics(st), do: Agent.get(st.fake, &Map.keys(&1.nodes))

  @impl true
  def start(st, topic) do
    call(st, :start, topic)
    Agent.update(st.fake, &track(&1, topic, 1))
    if d = get(st.fake, :start_delay), do: Process.sleep(d)

    {res, rest} =
      case Map.get(get(st.fake, :start), topic, []) do
        [] -> {:ok, []}
        [r | rest] -> {r, rest}
      end

    {res, crash} =
      case res do
        {:crash, r} -> {r, true}
        r -> {r, false}
      end

    Agent.update(st.fake, fn w ->
      w = track(%{w | start: Map.put(w.start, topic, rest)}, topic, -1)
      if res == :ok, do: put_in(w.nodes[topic], %{node0(w, topic) | up: true}), else: w
    end)

    after_(st, :start)
    if crash, do: raise("injected crash after start result #{inspect(res)}")
    res
  end

  @impl true
  def stop(st, topic) do
    call(st, :stop, topic)
    update(st.fake, fn w -> put_in(w.nodes[topic], %{node0(w, topic) | up: false}) end)
  end

  defp after_(st, action) do
    fault(st, action, :after)
    :ok
  end

  defp track(w, topic, d) do
    n = Map.get(w.starts_in_flight, topic, 0) + d
    %{w | starts_in_flight: Map.put(w.starts_in_flight, topic, n), max_in_flight: max(w.max_in_flight, n)}
  end
end
