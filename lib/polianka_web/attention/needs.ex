defmodule PoliankaWeb.Attention.Needs do
  @moduledoc """
  The Needs you page model: open decisions (one at a time) and quick approvals (permission requests and spec
  approvals, answered with their own allow option), built on the inbox model.

  Asks that delete, publish or upload (`irreversible_class`) are always decisions, never quick approvals, so
  "approve all" can not touch them. Items that are not asks (a proposal or ledger card) stay in the Inbox page
  and are counted in `:other`.

  `count/0` is the tab badge: decisions plus approvals, cached for a few seconds because every page shows it.
  """
  alias PoliankaWeb.InboxLive

  @ttl_ms 8_000
  @tab :polianka_needs_count

  @doc "`{:ok, %{decide: [item], approve: [item], other: n}}` or `{:error, msg}`."
  def load(only \\ nil) do
    with {:ok, m} <- InboxLive.model(only), do: {:ok, split(m)}
  end

  @doc false
  def split(m) do
    {ok, other} = Enum.split_with(m.approve, &quick?/1)
    %{decide: Enum.filter(m.decide, &is_map(&1["ask"])), approve: ok, other: length(other)}
  end

  defp quick?(%{"ask" => a}) when is_map(a), do: InboxLive.allow_option(a) != nil and not InboxLive.irreversible?(a)
  defp quick?(_), do: false

  @doc "Tab badge: decisions + approvals, or nil when unknown. Refreshes in the background when stale."
  def count do
    case :ets.lookup(tab(), :count) do
      [{_, n, at}] ->
        if now() - at > @ttl_ms, do: refresh(n)
        n

      [] ->
        refresh(nil)
        nil
    end
  end

  @doc "Store a freshly computed count (the page that just loaded the model knows it exactly)."
  def put_count(%{decide: d, approve: a}), do: :ets.insert(tab(), {:count, length(d) + length(a), now()})

  # mark the value fresh first so concurrent page loads do not each start a refresh
  defp refresh(old) do
    :ets.insert(tab(), {:count, old, now()})

    Task.start(fn ->
      with {:ok, m} <- load(), do: put_count(m)
    end)

    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)

  # owned by a process that never exits, so it survives the request that created it and hot reloads
  defp tab do
    if :ets.whereis(@tab) == :undefined do
      me = self()
      ref = make_ref()

      spawn(fn ->
        try do
          :ets.new(@tab, [:named_table, :public, :set, read_concurrency: true])
          send(me, {ref, :ok})
          Process.sleep(:infinity)
        rescue
          ArgumentError -> send(me, {ref, :ok})
        end
      end)

      receive do
        {^ref, :ok} -> :ok
      after
        1_000 -> :ok
      end
    end

    @tab
  end
end
