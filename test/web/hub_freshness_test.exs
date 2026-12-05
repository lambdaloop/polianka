defmodule PoliankaWeb.HubFreshnessTest do
  @moduledoc """
  Hub freshness, fault injection: each test breaks one thing the hub's live view depends on and checks that
  the view heals, or that the miss is counted. Covered: a view cookie with no endpoint config table, a PubSub
  restart (the page cache subscribes to folds again), a lost cache table (its owner recreates it), a failed
  background memo refresh (the entry is dropped, not served until its ttl).
  """
  use ExUnit.Case, async: false
  alias Polianka.{Counters, TestWait}
  alias PoliankaWeb.{PageCache, ViewOnly}

  @cache :polianka_web_page_cache

  defmodule NoTableEndpoint do
    @moduledoc false
    # what Phoenix raises when the endpoint's config table is missing (the endpoint is not running)
    def config(_key), do: raise("could not find ets table for endpoint #{inspect(__MODULE__)}")
  end

  setup do
    Counters.reset()
    :ok
  end

  defp count(site, kind \\ :fallback) do
    case Counters.all()[{kind, site}] do
      %{count: n} -> n
      _ -> 0
    end
  end

  defp ensure_pubsub do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    :ok
  end

  # a fresh page cache under this test (its table is owned by it, as in the hub); returns once it monitors PubSub
  defp fresh_page_cache do
    ensure_pubsub()
    if pid = Process.whereis(PageCache), do: GenServer.stop(pid)
    pc = start_supervised!(PageCache)
    TestWait.until(fn -> monitors?(pc, Process.whereis(Polianka.PubSub)) end)
    # the start finishes in handle_continue (code_vsn): a call is served only after it
    _ = :sys.get_state(pc, 60_000)
    :ok
  end

  defp monitors?(pid, target) do
    case Process.info(pid, :monitors) do
      {:monitors, mons} -> {:process, target} in mons
      _ -> false
    end
  end

  # the boot-time table belongs to the application: after this test deleted it, put one back, owned by a holder
  # process that stays up, so the tests after this one (pages, cold start) find it
  defp restore_boot_table do
    if :ets.whereis(@cache) == :undefined do
      parent = self()

      spawn(fn ->
        PoliankaWeb.Read.init_cache()
        send(parent, :restored)

        receive do
          :never -> :ok
        end
      end)

      receive do
        :restored -> :ok
      after
        5_000 -> :ok
      end
    end

    :ok
  end

  defp kill_pubsub do
    pid = Process.whereis(Polianka.PubSub)
    Process.exit(pid, :kill)
    TestWait.until(fn -> (p = Process.whereis(Polianka.PubSub)) != nil and p != pid end)
    TestWait.until(&registry_up?/0)
  end

  # the subscriber registry is rebuilt after the server pid returns; lookups raise until then
  defp registry_up? do
    _ = Registry.lookup(Polianka.PubSub, "registry_probe")
    true
  rescue
    ArgumentError -> false
  end

  describe "view cookie" do
    test "is minted from the app-env secret when the endpoint's config table is missing" do
      secret = String.duplicate("s", 64)
      Application.put_env(:polianka, NoTableEndpoint, secret_key_base: secret)
      on_exit(fn -> Application.delete_env(:polianka, NoTableEndpoint) end)
      now = System.os_time(:second)

      assert ViewOnly.secret_key_base(NoTableEndpoint) == secret
      assert %{"cookie" => cookie} = ViewOnly.mint("viewer-1", now + 600, now, NoTableEndpoint)
      assert is_binary(cookie) and cookie != ""
      assert count("ets_missing:endpoint_config") == 2
    end
  end

  describe "page cache" do
    test "a PubSub restart makes it subscribe to folds again, and the next fold drops its entries" do
      fresh_page_cache()
      tid = "hf_resub_#{System.unique_integer([:positive])}"

      kill_pubsub()
      # the page cache monitors the new PubSub pid only once its subscribe to folds has succeeded
      TestWait.until(fn -> monitors?(Process.whereis(PageCache), Process.whereis(Polianka.PubSub)) end)

      Phoenix.PubSub.subscribe(Polianka.PubSub, "topic_folds")
      k = {:hf, System.unique_integer()}
      assert PageCache.memo(k, fn -> 1 end, scope: tid) == 1
      Phoenix.PubSub.broadcast(Polianka.PubSub, "topic_folds", {:folded, tid})
      assert_receive {:folded, ^tid}
      _ = :sys.get_state(PageCache)
      assert PageCache.memo(k, fn -> 2 end, scope: tid) == 2
    end

    test "a lost cache table is recreated by its owner, and a read in the gap is a counted miss" do
      fresh_page_cache()
      on_exit(&restore_boot_table/0)
      tid = "hf_tbl_#{System.unique_integer([:positive])}"
      k = {:hf, System.unique_integer()}
      assert PageCache.memo(k, fn -> :a end, scope: tid) == :a

      :ets.delete(@cache)
      before = count("ets_missing:page_cache")
      # no table: the value is computed, nothing is stored, and the miss is counted
      assert PageCache.memo(k, fn -> :b end, scope: tid) == :b
      assert count("ets_missing:page_cache") > before

      # the owner checks its table on each tick (one second) and creates it again
      TestWait.until(fn -> :ets.whereis(@cache) != :undefined end)
      assert PageCache.memo(k, fn -> :c end, scope: tid) == :c
      assert PageCache.memo(k, fn -> :d end, scope: tid) == :c
    end

    test "a failed background refresh drops the entry, so the next read recomputes it" do
      fresh_page_cache()
      tid = "hf_refresh_#{System.unique_integer([:positive])}"
      k = {:hf, System.unique_integer()}
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      f = fn ->
        n = Agent.get_and_update(calls, fn n -> {n + 1, n + 1} end)
        if n == 2, do: raise("refresh failed"), else: "v#{n}"
      end

      # refresh: -1 makes every read a refresh: the second read serves the entry and starts a refresh that fails
      assert PageCache.memo(k, f, scope: tid, refresh: -1, ttl: 60_000) == "v1"
      assert PageCache.memo(k, f, scope: tid, refresh: -1, ttl: 60_000) == "v1"
      TestWait.until(fn -> count("memo:refresh", :crash) == 1 end)
      TestWait.until(fn -> :ets.lookup(@cache, {:memo, PageCache.code_vsn(), k}) == [] end)

      assert PageCache.memo(k, f, scope: tid, refresh: 30_000, ttl: 60_000) == "v3"
    end
  end
end
