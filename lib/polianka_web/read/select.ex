defmodule PoliankaWeb.Read.Select do
  @moduledoc """
  Picks who answers a page read (lane L): the old reader (`PoliankaWeb.Read`) or the home reader
  (`PoliankaWeb.Read.Home`), by the `page` switch of the topic this node is home of.

      old     PoliankaWeb.Read answers (and every read on the hub, which is home of no topic)
      shadow  PoliankaWeb.Read answers, Read.Home runs next to it and `Polianka.Records.Shadow` compares
      new     Read.Home answers

  `PoliankaWeb.Components.Data` sends here only the reads in `Read.Home.funs/0`, and only when the configured
  read module is `PoliankaWeb.Read` (a test stub keeps answering everything).
  """
  alias Polianka.Machine.Pages, as: MachinePages
  alias Polianka.Records.{Shadow, Switch}
  alias PoliankaWeb.Read.Home

  @kind "page"

  @doc "True when `fun` has a home version this module can route."
  def routes?(fun), do: fun in Home.funs()

  @doc "The mode for this node's home topic (`\"old\"` on the hub or when the switch cannot be read)."
  def mode do
    case Home.topic() do
      tid when is_binary(tid) -> {mode_of(tid), tid}
      _ -> {"old", nil}
    end
  end

  defp mode_of(tid) do
    Switch.mode(Home.store(), @kind, tid)
  catch
    kind, reason -> Polianka.Safe.fallback(:select_mode_of, kind, reason, "old")
  end

  def node(nid, opts \\ []), do: dispatch(:node, [nid, opts])
  def transcript(nid, opts \\ []), do: dispatch(:transcript, [nid, opts])
  def open_asks(nid, opts \\ []), do: dispatch(:open_asks, [nid, opts])

  @doc false
  def dispatch(fun, [nid, opts] = args) do
    case machine(nid) do
      nil ->
        by_mode(fun, args)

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

  defp by_mode(fun, args) do
    case mode() do
      {"new", _} ->
        apply(Home, fun, args)

      {"shadow", tid} ->
        old = apply(PoliankaWeb.Read, fun, args)
        Shadow.run(@kind, tid, old, fn -> apply(Home, fun, args) end, ignore: ["timeout"])

      _ ->
        apply(PoliankaWeb.Read, fun, args)
    end
  end
end
