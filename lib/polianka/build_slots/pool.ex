defmodule Polianka.BuildSlots.Pool do
  @moduledoc "K slots of one (repo, toolchain). Never runs external programs; leases are monitored."
  alias Polianka.Persist.Raw

  use GenServer

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {Polianka.BuildSlots.Registry, opts[:key]}})

  def call(pid, msg, timeout) do
    GenServer.call(pid, msg, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {reason, _} -> {:error, {:down, reason}}
  end

  @vsn 2

  defmodule State do
    @moduledoc false
    # vsn 2: struct (vsn 1 was a plain map with the same keys)
    @enforce_keys [:slots]
    defstruct [:slots, vsn: 2, leases: %{}, waiting: []]
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: %{st | vsn: @vsn}
  defp migrate(st) when is_map(st), do: State |> struct(st) |> migrate()

  @impl true
  def init(opts) do
    root = opts[:root]
    File.mkdir_p!(root)

    slots =
      for n <- 1..opts[:k], into: %{} do
        dir = Path.join(root, "slot-#{n}")
        File.mkdir_p!(dir)

        commit =
          case File.read(dir <> ".commit") do
            {:ok, c} -> String.trim(c)
            _ -> nil
          end

        {n, %{slot: n, dir: dir, commit: commit, lease: nil}}
      end

    {:ok, %State{slots: slots}}
  end

  @impl true
  def handle_call(:slots, _from, st), do: {:reply, Enum.map(Map.values(st.slots), &Map.take(&1, [:slot, :commit])), st}

  def handle_call(:status, _from, st),
    do: {:reply, %{slots: Map.values(st.slots), waiting: length(st.waiting)}, st}

  def handle_call({:lease, ranking, owner, deadline}, from, st) do
    case grant(st, ranking, owner) do
      {:ok, l, st} ->
        {:reply, {:ok, l}, st}

      :none ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:reply, {:error, :busy}, st}
        else
          Process.send_after(self(), :expire, max(deadline - System.monotonic_time(:millisecond), 0) + 1)
          {:noreply, %{st | waiting: st.waiting ++ [{from, ranking, owner, deadline}]}}
        end
    end
  end

  def handle_call({:release, id, built}, _from, st), do: {:reply, :ok, st |> release(id, built) |> serve()}

  @impl true
  def handle_info({:DOWN, mref, :process, _, _}, st) do
    case Enum.find(st.leases, fn {_, l} -> l.mref == mref end) do
      {id, _} -> {:noreply, st |> release(id, nil) |> serve()}
      nil -> {:noreply, st}
    end
  end

  def handle_info(:expire, st) do
    now = System.monotonic_time(:millisecond)
    {gone, keep} = Enum.split_with(st.waiting, fn {_, _, _, d} -> d <= now end)
    Enum.each(gone, fn {from, _, _, _} -> GenServer.reply(from, {:error, :busy}) end)
    {:noreply, %{st | waiting: keep}}
  end

  defp grant(st, ranking, owner) do
    ranking = if ranking == [], do: Enum.map(Map.keys(st.slots), &{&1, 0}), else: ranking

    case Enum.find(ranking, fn {n, _} -> st.slots[n] && st.slots[n].lease == nil end) do
      nil ->
        :none

      {n, _} ->
        id = make_ref()
        mref = Process.monitor(owner)
        slot = st.slots[n]

        st = %{
          st
          | slots: Map.put(st.slots, n, %{slot | lease: id}),
            leases: Map.put(st.leases, id, %{slot: n, mref: mref, owner: owner})
        }

        {:ok, %{id: id, pool: self(), slot: n, dir: slot.dir, commit: slot.commit}, st}
    end
  end

  defp release(st, id, built) do
    case Map.pop(st.leases, id) do
      {nil, _} ->
        st

      {l, leases} ->
        Process.demonitor(l.mref, [:flush])
        slot = st.slots[l.slot]
        # an unknown result leaves the slot's commit unknown (still warm, just ranked last)
        commit = built

        if commit,
          do: Raw.write(:marker, slot.dir <> ".commit", commit),
          else: File.rm(slot.dir <> ".commit")

        %{st | leases: leases, slots: Map.put(st.slots, l.slot, %{slot | lease: nil, commit: commit})}
    end
  end

  defp serve(st) do
    now = System.monotonic_time(:millisecond)

    {st, waiting} =
      Enum.reduce(st.waiting, {st, []}, fn {from, ranking, owner, deadline} = w, {st, acc} ->
        cond do
          deadline - 100 <= now ->
            GenServer.reply(from, {:error, :busy})
            {st, acc}

          true ->
            case grant(st, ranking, owner) do
              {:ok, l, st} -> GenServer.reply(from, {:ok, l}) && {st, acc}
              :none -> {st, [w | acc]}
            end
        end
      end)

    %{st | waiting: Enum.reverse(waiting)}
  end
end
