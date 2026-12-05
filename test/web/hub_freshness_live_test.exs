defmodule PoliankaWeb.HubFreshnessLiveTest do
  @moduledoc """
  Hub freshness, live pages: each test breaks one thing a live page depends on and checks that the page heals, or
  that the miss is counted. Covered: a PubSub restart (the session stream resubscribes; a sidebar page reloads on its
  own path), a lost stream table (recreated on the next write, the miss counted), a killed stream server (reads count
  as misses until a watch restarts it), and a link whose queue is full (the live event is dropped and counted).
  """
  use ExUnit.Case, async: false
  alias Polianka.{Counters, TestWait}
  alias Polianka.Events.LiveOut
  alias PoliankaWeb.PubSubWatch
  alias PoliankaWeb.SessionLive.LiveText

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

  # kills the PubSub server and waits until a new one is registered (the supervisor restarts it)
  defp kill_pubsub do
    old = Process.whereis(Polianka.PubSub)
    Process.exit(old, :kill)
    TestWait.until(fn -> (pid = Process.whereis(Polianka.PubSub)) != nil and pid != old end)
    TestWait.until(&registry_up?/0)
    :ok
  end

  # the subscriber registry is rebuilt after the server pid returns; lookups raise until then
  defp registry_up? do
    _ = Registry.lookup(Polianka.PubSub, "registry_probe")
    true
  rescue
    ArgumentError -> false
  end

  defp unique(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  defp stream_text(_nid, text), do: %{"ev" => "text_delta", "text" => text}

  test "a session stream resubscribes to its node after a PubSub restart" do
    ensure_pubsub()
    nid = unique("n_live")
    LiveText.watch(unique("t"), nid)
    :sys.get_state(LiveText)
    before = count("pubsub:resubscribe")
    kill_pubsub()
    _ = :sys.get_state(LiveText)
    TestWait.until(fn -> count("pubsub:resubscribe") > before end)

    :ok = Phoenix.PubSub.subscribe(Polianka.PubSub, LiveText.topic(nid))
    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:" <> nid, {:stream, nid, stream_text(nid, "hi")})
    assert_receive {:live, ^nid, _op}, 1_000
  end

  # a repeated resubscribe must replace the registration, not add one: a second registration
  # would deliver every delta twice
  test "a repeated resubscribe does not double the registrations" do
    ensure_pubsub()
    nid = unique("n_dup")
    LiveText.watch(unique("t"), nid)
    :sys.get_state(LiveText)
    lt = Process.whereis(LiveText)
    send(lt, :resub)
    send(lt, :resub)
    _ = :sys.get_state(LiveText)

    mine = for {pid, _} <- Registry.lookup(Polianka.PubSub, "node:" <> nid), pid == lt, do: pid
    assert length(mine) == 1
  end

  test "a lost stream table is recreated on the next write and the miss is counted" do
    ensure_pubsub()
    nid = unique("n_tbl")
    LiveText.watch(unique("t"), nid)
    :sys.get_state(LiveText)
    before = count("ets_missing:live_text")

    :ets.delete(:polianka_live_text)
    assert LiveText.get(nid) == nil
    assert count("ets_missing:live_text") > before

    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:" <> nid, {:stream, nid, stream_text(nid, "hi")})
    TestWait.until(fn -> LiveText.get(nid) == {"hi", :on} end)
  end

  test "a killed stream server counts reads as misses until a watch restarts it" do
    ensure_pubsub()
    nid = unique("n_kill")
    LiveText.watch(unique("t"), nid)
    :sys.get_state(LiveText)
    pid = Process.whereis(LiveText)
    before = count("ets_missing:live_text")

    Process.exit(pid, :kill)
    TestWait.until(fn -> not Process.alive?(pid) end)

    assert LiveText.get(nid) == nil
    assert count("ets_missing:live_text") == before + 1

    LiveText.watch(unique("t"), nid)
    TestWait.until(fn -> is_pid(Process.whereis(LiveText)) and Process.whereis(LiveText) != pid end)
  end

  test "a live event is dropped and counted when the link's queue is full" do
    # a link that never reads: its queue fills with junk and the live events behind it are dropped
    pid =
      spawn(fn ->
        receive do
          :never -> :ok
        end
      end)

    for _ <- 1..500, do: send(pid, :junk)
    :persistent_term.put(:polianka_live_out, pid)

    on_exit(fn ->
      :persistent_term.erase(:polianka_live_out)
      Process.exit(pid, :kill)
    end)

    before = count("live_out:drop")
    assert :ok = LiveOut.relay("s_drop", stream_text("s_drop", "x"))
    assert count("live_out:drop") == before + 1
  end

  test "a sidebar page reloads on its own path once PubSub is back after a restart" do
    ensure_pubsub()
    old = Process.whereis(Polianka.PubSub)
    ref = Process.monitor(old)
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, pubsub_ref: ref, pubsub_path: "/n/abc?x=1"}}

    kill_pubsub()
    assert_receive {:DOWN, ^ref, :process, ^old, _}, 1_000

    {:halt, socket} = PubSubWatch.pubsub_watch({:DOWN, ref, :process, old, :killed}, socket)
    assert socket.assigns.pubsub_ref == nil
    assert_receive :pubsub_back, 1_000

    {:halt, socket} = PubSubWatch.pubsub_watch(:pubsub_back, socket)
    assert {:live, :redirect, %{to: "/n/abc?x=1"}} = socket.redirected
    assert is_reference(socket.assigns.pubsub_ref)
  end

  test "watch returns only once the node is subscribed, so a delta right after join is not lost" do
    ensure_pubsub()
    TestWait.until(&registry_up?/0)
    LiveText.watch(nil, unique("warm"), self())
    lt = Process.whereis(LiveText)
    nid = unique("n_watch")

    watcher =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    :sys.suspend(lt)
    on_exit(fn -> if Process.alive?(lt), do: :sys.resume(lt) end)
    task = Task.async(fn -> LiveText.watch(nil, nid, watcher) end)
    refute Task.yield(task, 100)
    :sys.resume(lt)
    assert Task.await(task) == :ok
    assert Enum.any?(Registry.lookup(Polianka.PubSub, "node:" <> nid), fn {pid, _} -> pid == lt end)
    send(watcher, :stop)
  end
end
