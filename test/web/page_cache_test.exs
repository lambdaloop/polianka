defmodule PoliankaWeb.PageCacheTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.PageCache

  setup do
    PoliankaWeb.Read.init_cache()
    :ok
  end

  defp counter, do: :counters.new(1, [])

  defp reader(c, value) do
    fn ->
      :counters.add(c, 1, 1)
      value
    end
  end

  test "a value is read once and then served from the memo" do
    c = counter()
    k = {:t, System.unique_integer()}
    assert PageCache.memo(k, reader(c, :a), scope: "tpc1") == :a
    assert PageCache.memo(k, reader(c, :b), scope: "tpc1") == :a
    assert :counters.get(c, 1) == 1
  end

  test "a fold of the topic drops its entries at once, other topics keep theirs" do
    c = counter()
    k1 = {:t, System.unique_integer()}
    k2 = {:t, System.unique_integer()}
    PageCache.memo(k1, reader(c, 1), scope: "tpc2")
    PageCache.memo(k2, reader(c, 2), scope: "tpc3")

    assert [^k1] = PageCache.invalidate("tpc2")
    assert PageCache.memo(k1, reader(c, 11), scope: "tpc2") == 11
    assert PageCache.memo(k2, reader(c, 22), scope: "tpc3") == 2
  end

  test "the topic server's fold message reaches the cache process" do
    c = counter()
    k = {:t, System.unique_integer()}
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    if pid = Process.whereis(PageCache), do: GenServer.stop(pid)
    start_supervised!(PageCache)
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topic_folds")
    PageCache.memo(k, reader(c, 1), scope: "tpc4")
    Phoenix.PubSub.broadcast(Polianka.PubSub, "topic_folds", {:folded, "tpc4"})
    assert_receive {:folded, "tpc4"}
    :sys.get_state(PageCache)
    assert PageCache.memo(k, reader(c, 2), scope: "tpc4") == 2
  end

  test "a fold of transcript-only events keeps cards/topic/badge entries, a post or claim drops them" do
    c = counter()
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    if pid = Process.whereis(PageCache), do: GenServer.stop(pid)
    start_supervised!(PageCache)
    tid = "tpc7_#{System.unique_integer([:positive])}"
    keys = [{:cards, "n1"}, {:topic, tid}, {:jb, "n1"}]
    Enum.each(keys, &PageCache.memo(&1, reader(c, :old), scope: tid))
    PageCache.memo({:report, "n1"}, reader(c, :old), scope: tid)

    fold = fn kinds ->
      Phoenix.PubSub.broadcast(Polianka.PubSub, "topic_folds", {:folded, tid, kinds})
      :sys.get_state(PageCache)
    end

    fold.(["tool_done", "tool_start", "thinking", "text_delta"])
    for k <- keys, do: assert(PageCache.memo(k, reader(c, :new), scope: tid) == :old)
    # a report holds the last chat lines and test runs: transcript events drop it
    assert PageCache.memo({:report, "n1"}, reader(c, :new), scope: tid) == :new

    fold.(["tool_done", "post.created"])
    for k <- keys, do: assert(PageCache.memo(k, reader(c, :new), scope: tid) == :new)

    fold.(["session.status"])
    assert PageCache.memo({:jb, "n1"}, reader(c, :newer), scope: tid) == :newer

    # unknown shape: drop
    fold.([nil])
    assert PageCache.memo({:cards, "n1"}, reader(c, :newest), scope: tid) == :newest
  end

  test "a read that was running while the topic folded is not kept" do
    c = counter()
    k = {:t, System.unique_integer()}

    slow = fn ->
      PageCache.invalidate("tpc5")
      :counters.add(c, 1, 1)
      :old
    end

    assert PageCache.memo(k, slow, scope: "tpc5") == :old
    assert PageCache.memo(k, reader(c, :new), scope: "tpc5") == :new
    assert :counters.get(c, 1) == 2
  end

  test "errors and unscoped values are not kept" do
    c = counter()
    k = {:t, System.unique_integer()}
    PageCache.memo(k, reader(c, {:error, :timeout}), scope: "tpc6")
    PageCache.memo(k, reader(c, {:ok, 1}), scope: "tpc6")
    assert PageCache.memo(k, reader(c, {:ok, 2}), scope: "tpc6") == {:ok, 1}
    k2 = {:t, System.unique_integer()}
    PageCache.memo(k2, reader(c, 1))
    assert PageCache.memo(k2, reader(c, 2)) == 2
  end

  test "the scope can come from the value" do
    c = counter()
    k = {:t, System.unique_integer()}
    sc = fn {:ok, %{topic: t}} -> t end
    PageCache.memo(k, reader(c, {:ok, %{topic: "tpc7"}}), scope: sc)
    PageCache.invalidate("tpc7")
    assert PageCache.memo(k, reader(c, {:ok, %{topic: "tpc7", n: 2}}), scope: sc) == {:ok, %{topic: "tpc7", n: 2}}
  end

  test "the hard age limit drops entries nobody announces" do
    c = counter()
    k = {:t, System.unique_integer()}
    PageCache.memo(k, reader(c, 1), scope: "tpc8", ttl: 30)
    assert PageCache.memo(k, reader(c, 2), scope: "tpc8", ttl: 30) == 1
    Process.sleep(60)
    assert PageCache.memo(k, reader(c, 3), scope: "tpc8", ttl: 30) == 3
  end

  test "loading changed code makes every cached value unreachable" do
    :persistent_term.put({PageCache, :mods}, [PoliankaWeb.PageCacheTest.Probe])
    on_exit(fn -> :persistent_term.erase({PageCache, :mods}) end)
    load_probe(1)
    v1 = PageCache.code_vsn()
    assert v1 == PageCache.code_vsn()

    c = counter()
    k = {:t, System.unique_integer()}
    assert PageCache.memo(k, reader(c, :before), scope: "tpc9") == :before
    assert PageCache.memo(k, reader(c, :x), scope: "tpc9") == :before

    load_probe(2)
    refute PageCache.code_vsn() == v1
    assert PageCache.memo(k, reader(c, :after), scope: "tpc9") == :after
    PageCache.drop_old(PageCache.code_vsn())
    assert PageCache.memo(k, reader(c, :zzz), scope: "tpc9") == :after
  end

  defp load_probe(n) do
    :code.purge(PoliankaWeb.PageCacheTest.Probe)
    :code.delete(PoliankaWeb.PageCacheTest.Probe)
    Code.compile_string("defmodule PoliankaWeb.PageCacheTest.Probe do\n def v, do: #{n}\nend")
  end
end
