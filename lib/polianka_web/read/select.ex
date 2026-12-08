defmodule PoliankaWeb.Read.Select do
  @moduledoc """
  Picks who answers a page read (lane L): the home reader (`PoliankaWeb.Read.Home`) on a node that is home of a
  topic, the hub reader (`PoliankaWeb.Read`) on the hub, which is home of no topic.

  `PoliankaWeb.Components.Data` and `PoliankaWeb.HomeLive.Pages` send here only the reads in `Read.Home.funs/0`
  and `Read.HomeTopic.funs/0`, and only when the configured read module is `PoliankaWeb.Read` (a test stub keeps
  answering everything). A topic read (`HomeTopic`) goes to the topic's node only on a machine serving the topic's
  pages (`machine_topic/1`); anywhere else the hub reader answers it, as before.
  """
  alias Polianka.Machine.Pages, as: MachinePages
  alias PoliankaWeb.Read.{Home, HomeTopic}

  @doc "True when `fun` has a home version this module can route."
  def routes?(fun), do: fun in Home.funs() or fun in HomeTopic.funs()

  def topic(tid, opts \\ []), do: topic_dispatch(:topic, [tid, opts])
  def manager(tid, opts \\ []), do: topic_dispatch(:manager, [tid, opts])
  def feed(tid, opts \\ []), do: topic_dispatch(:feed, [tid, opts])
  def table(tid, table, opts \\ []), do: topic_dispatch(:table, [tid, table, opts])
  def overview(tid, opts \\ []), do: topic_dispatch(:overview, [tid, opts])

  @doc false
  def topic_dispatch(fun, [tid | rest] = args) do
    case machine_topic(tid) do
      nil -> apply(PoliankaWeb.Read, fun, args)
      tid -> with {:ok, res} <- MachinePages.call(tid, {:topic, fun, rest}), do: res
    end
  end

  @doc """
  `tid` when this BEAM is a machine running the home pages and serves `tid`'s pages now (or its node is down, so the
  read fails fast with `{:error, :node_down}`), else nil.
  """
  def machine_topic(tid) when is_binary(tid) do
    with true <- MachinePages.running?(),
         nil <- Home.topic(),
         true <- tid in MachinePages.topics(),
         s when s in [true, :down] <- MachinePages.serves(tid) do
      tid
    else
      _ -> nil
    end
  end

  def machine_topic(_), do: nil

  def node(nid, opts \\ []), do: dispatch(:node, [nid, opts])
  def transcript(nid, opts \\ []), do: dispatch(:transcript, [nid, opts])
  def open_asks(nid, opts \\ []), do: dispatch(:open_asks, [nid, opts])

  @doc false
  def dispatch(fun, [nid, opts] = args) do
    case machine(nid) do
      nil ->
        local(fun, args)

      tid ->
        case MachinePages.call(tid, {:home, fun, nid, opts}) do
          {:ok, {:ok, _seq, v}} -> {:ok, v}
          {:ok, {:error, _seq, why}} -> {:error, why}
          {:error, why} -> {:error, why}
        end
    end
  end

  @doc """
  On a machine running the home pages (`Polianka.Machine.Pages`, no topic node in this BEAM): the homed topic of
  `nid` when this machine serves its pages now, else nil (the old reader answers, as on the hub). A topic whose
  node does not run is returned too, so the read fails fast with `{:error, :node_down}` and the page says so.
  """
  def machine(nid) do
    with true <- MachinePages.running?(),
         nil <- Home.topic(),
         {_, tid} <- MachinePages.lookup(nid),
         s when s in [true, :down] <- MachinePages.serves(tid) do
      tid
    else
      _ -> nil
    end
  end

  defp local(fun, args) do
    if is_binary(Home.topic()), do: apply(Home, fun, args), else: apply(PoliankaWeb.Read, fun, args)
  end
end
