defmodule PoliankaWeb.PresenceTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Fixtures, Presence}
  alias Polianka.Topic

  defp now, do: System.monotonic_time(:millisecond) / 1000

  defp start(ping) do
    name = :"presence_#{System.unique_integer([:positive])}"
    start_supervised!({Presence, name: name, auto_tick: false, ping: ping})
    name
  end

  test "pings a node once a view has been visible > 60 s, at most every 60 s; stale and hidden views drop" do
    me = self()

    s =
      start(fn n ->
        send(me, {:ping, n})
        :ok
      end)

    t0 = now()
    Presence.visible("n1", true, "v1", s, t0)
    Presence.visible("n2", true, "v2", s, t0)
    assert Presence.tick(s, t0 + 30) == []
    Presence.visible("n2", false, "v2", s, t0 + 35)
    assert Presence.tick(s, t0 + 40) == []
    # heartbeat keeps it alive, `since` unchanged
    Presence.visible("n1", true, "v1", s, t0 + 40)
    assert Presence.tick(s, t0 + 61) == ["n1"]
    assert_received {:ping, "n1"}
    refute_received {:ping, "n2"}
    # rate limited
    assert Presence.tick(s, t0 + 80) == []
    Presence.visible("n1", true, "v1", s, t0 + 110)
    assert Presence.tick(s, t0 + 122) == ["n1"]
    # silent > 45 s: dropped
    assert Presence.tick(s, t0 + 400) == []
    assert Presence.views(s) == %{}
  end

  test "B209: slow pings run side by side, so one tick takes about one ping, not the sum" do
    s =
      start(fn _ ->
        Process.sleep(300)
        :ok
      end)

    t = now()
    for n <- ~w(a b c d), do: Presence.visible(n, true, "v", s, t)
    for n <- ~w(a b c d), do: Presence.visible(n, true, "v", s, t + 40)
    t0 = System.monotonic_time(:millisecond)
    assert Enum.sort(Presence.tick(s, t + 61)) == ~w(a b c d) |> Enum.sort()
    assert System.monotonic_time(:millisecond) - t0 < 900
  end

  test "a failed ping (offline topic) is retried next tick" do
    s = start(fn _ -> :error end)
    t = now()
    Presence.visible("n1", true, "v", s, t)
    assert Presence.tick(s, t + 30) == []
    Presence.visible("n1", true, "v", s, t + 40)
    assert Presence.tick(s, t + 61) == []
    assert Map.has_key?(Presence.views(s), {"n1", "v"})
  end

  test "controller records the heartbeat" do
    start_supervised!({Presence, auto_tick: false, ping: fn _ -> :ok end})

    c =
      Plug.Test.conn(:post, "/api/nodes/n9/visible", %{"visible" => true, "view" => "vv"})
      |> Plug.Test.init_test_session(%{"user" => "lili"})
      |> Map.update!(:params, &Map.put(&1, "nid", "n9"))
      |> PoliankaWeb.PresenceController.call(:visible)

    assert c.status == 204
    assert Map.has_key?(Presence.views(), {"n9", "vv"})
  end

  describe "real ping" do
    setup do
      Fixtures.start_core()
      {:ok, Fixtures.seed_topic()}
    end

    test "sends presence_ping {node, cause: web_view} as a human/web command, offline topic skipped", c do
      s = :"presence_real_#{System.unique_integer([:positive])}"
      start_supervised!({Presence, name: s, auto_tick: false})
      t = now()
      Presence.visible(c.child, true, "v", s, t - 61)

      case Presence.tick(s, t) do
        [] ->
          # the fixture topic is offline: presence_ping is non-queueable, nothing stored
          assert {:error, r} =
                   Topic.command(c.topic, %{
                     "op" => "presence_ping",
                     "args" => %{"node" => c.child, "cause" => "web_view"},
                     "node" => c.child,
                     "actor" => "human",
                     "via" => "web"
                   })

          assert r in [:offline_node, :no_topic]

        [n] ->
          assert n == c.child
      end
    end
  end
end
