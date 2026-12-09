defmodule PoliankaWeb.RootCardsTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.PageCache
  alias PoliankaWeb.RootCards

  defmodule EmptyRead do
    def table(_tid, _table), do: {:ok, []}
    def table(_tid, _table, _opts), do: {:ok, []}
  end

  defp keep(tid, nid, cards, started_us \\ :erlang.monotonic_time(:microsecond)) do
    PageCache.keep_put({tid, nid}, {PageCache.code_vsn(), started_us, cards})
  end

  test "kept cards are served at once, without a build" do
    tid = "rc-" <> Integer.to_string(System.unique_integer([:positive]))
    keep(tid, "n1", [%{id: "c1"}])

    assert RootCards.cards("n1", tid, true) == [%{id: "c1"}]
  end

  test "a fold makes the kept cards stale but they are still served, and a rebuild announces itself" do
    tid = "rc-" <> Integer.to_string(System.unique_integer([:positive]))
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> tid)
    Polianka.Config.put_test(:test_web_read, EmptyRead)
    keep(tid, "n1", [%{id: "old"}], :erlang.monotonic_time(:microsecond) - 1_000)
    PageCache.invalidate(tid)

    assert RootCards.cards("n1", tid, true) == [%{id: "old"}]
    # the background rebuild reads a topic that has no rows here: the cards change, so the page is told
    assert_receive {:root_asks, "n1"}, 5_000
    assert [{_, _, {_, _, new}, _}] = PageCache.keep_get({tid, "n1"})
    assert new != [%{id: "old"}]
  end

  test "a page that is not a manager page does not use the kept cards" do
    tid = "rc-" <> Integer.to_string(System.unique_integer([:positive]))
    keep(tid, "n2", [%{id: "kept"}])

    refute RootCards.cards("n2", tid, false) == [%{id: "kept"}]
  end
end
