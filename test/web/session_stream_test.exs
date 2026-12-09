defmodule PoliankaWeb.SessionStreamTest do
  use ExUnit.Case, async: false

  alias PoliankaWeb.SessionLive.LiveText

  setup_all do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    :ok
  end

  setup do
    Application.put_env(:polianka, :live_text_grace_ms, 50)
    on_exit(fn -> Application.delete_env(:polianka, :live_text_grace_ms) end)
    restart_live_text()
    :ok
  end

  # LiveText is one node-wide process. A PubSub outage another module left behind (skeleton_test stops the
  # bus) leaves its 200 ms resubscribe retry pending; the first retry that lands during this test republishes
  # every live row from offset 0 (a legit recovery, but not this test's chunk). A fresh process has no such retry.
  defp restart_live_text do
    if pid = Process.whereis(LiveText), do: GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  defp delta(n, d),
    do: Phoenix.PubSub.broadcast(Polianka.PubSub, "node:" <> n, {:stream, n, %{"ev" => "text_delta", "text" => d}})

  test "robustness 8: only appended text is sent, coalesced, to the viewed session only" do
    n = "ls_#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Polianka.PubSub, LiveText.topic(n))
    Phoenix.PubSub.subscribe(Polianka.PubSub, LiveText.topic("other_" <> n))
    LiveText.watch(nil, n)
    Process.sleep(50)
    delta(n, "Hel")
    delta(n, "lo")
    assert_receive {:live, ^n, :reset}, 500
    assert_receive {:live, ^n, :chunk, 0, "Hello"}, 500
    delta(n, " world")
    assert_receive {:live, ^n, :chunk, 5, " world"}, 500
    refute_received {:live, "other_" <> _, _, _}
    # H3 / 130: a reconnecting page replays the whole text so far
    assert LiveText.get(n) == {"Hello world", :on}
    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:" <> n, {:stream, n, %{"ev" => "turn_done"}})
    assert_receive {:live, ^n, :done}, 500
    assert LiveText.get(n) == nil
  end

  test "TS-root frames on stream:<tid> are filtered by node" do
    n = "ls_#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Polianka.PubSub, LiveText.topic(n))
    LiveText.watch("tt_" <> n, n)
    Process.sleep(50)

    f = fn node, d ->
      {:ext_stream, "tt_" <> n,
       %{"node" => node, "ev" => %{"type" => "message_update", "delta" => %{"type" => "text_delta", "delta" => d}}}}
    end

    Phoenix.PubSub.broadcast(Polianka.PubSub, "stream:tt_" <> n, f.("x", "NOPE"))
    Phoenix.PubSub.broadcast(Polianka.PubSub, "stream:tt_" <> n, f.(n, "mine"))
    assert_receive {:live, ^n, :chunk, 0, "mine"}, 500
    refute_received {:live, ^n, :chunk, _, "NOPE"}
  end

  test "subscriptions are dropped after the page leaves (grace)" do
    n = "ls_#{System.unique_integer([:positive])}"
    page = spawn(fn -> receive do: (:stop -> :ok) end)
    LiveText.watch(nil, n, page)
    Process.sleep(50)
    delta(n, "x")
    Process.sleep(100)
    assert LiveText.get(n) == {"x", :on}
    send(page, :stop)
    Process.sleep(200)
    assert LiveText.get(n) == nil
  end
end
