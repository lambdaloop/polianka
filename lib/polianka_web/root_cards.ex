defmodule PoliankaWeb.RootCards do
  @moduledoc """
  The inline cards of a topic manager page, served from the last build.

  A manager page has thousands of cards (`PoliankaWeb.Read.Timeline.cards/4`, about a second on a big topic) and a
  fold of its topic drops every `PageCache.memo/3` entry, so a click waited for a full build. Here the last build is
  kept past a fold: `cards/3` returns it at once, and when a fold made it stale one rebuild runs in the background
  (one at a time per page, at most one a second). A rebuild that changed the cards tells the page
  (`{:root_asks, nid}` on `"topic:<tid>"`, which the page answers with `Transcript.load_asks/1`), so it shows the
  new cards a moment later instead of making the click wait.

  Not kept: a build of another code version, one older than `@max_age_ms`, a failed rebuild (the last good cards
  stay). The first read of a page builds in the caller. A child page's cards are not kept here (they are small and
  memoized by `Load`).
  """
  alias Polianka.Counters
  alias PoliankaWeb.PageCache
  alias PoliankaWeb.Read.Timeline

  @gap_ms 1_000
  @max_age_ms 300_000

  @doc "The cards of the page `nid` of topic `tid` (`root`: a topic manager page, served from the last build)."
  def cards(nid, tid, true) when is_binary(tid), do: root(nid, tid)
  def cards(nid, tid, root), do: Timeline.cards(nid, tid, root)

  defp root(nid, tid) do
    key = {tid, nid}
    vsn = PageCache.code_vsn()
    now = System.monotonic_time(:millisecond)

    case PageCache.keep_get(key) do
      [{_, at, {^vsn, started_us, cards}, _}] when now - at < @max_age_ms ->
        if PageCache.inv_at(tid) > started_us, do: rebuild_later(key, vsn, at)
        cards

      _ ->
        build(key, vsn)
    end
  end

  # in the caller: nothing is kept yet (first read of this page, a new code version, or an entry that aged out)
  defp build(key, vsn) do
    started_us = :erlang.monotonic_time(:microsecond)
    {tid, nid} = key
    cards = Timeline.cards(nid, tid, true)
    PageCache.keep_put(key, {vsn, started_us, cards})
    cards
  end

  defp rebuild_later(key, vsn, built_at) do
    if PageCache.keep_claim(key) do
      callers = [self() | Process.get(:"$callers", [])]

      Task.Supervisor.start_child(Polianka.Tasks, fn ->
        Process.put(:"$callers", callers)
        rebuild(key, vsn, built_at)
      end)
    end
  end

  # at most one build a second: wait out the rest of the gap since the last build, then read the folded topic
  defp rebuild(key, vsn, built_at) do
    wait = max(0, built_at + @gap_ms - System.monotonic_time(:millisecond))

    receive do
    after
      wait -> :ok
    end

    old = kept(key)
    cards = build(key, vsn)
    if :erlang.phash2(cards) != :erlang.phash2(old), do: announce(key)
  catch
    kind, reason -> Counters.crash("root_cards:rebuild", {kind, reason})
  after
    PageCache.keep_release(key)
  end

  defp kept(key) do
    case PageCache.keep_get(key) do
      [{_, _, {_, _, cards}, _}] -> cards
      _ -> nil
    end
  end

  defp announce({tid, nid}),
    do: Phoenix.PubSub.broadcast(Polianka.PubSub, "topic:" <> tid, {:root_asks, nid})
end
