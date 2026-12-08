defmodule Polianka.Records.SettingsTest do
  # lane B unit level: the command hook, writers, topic records and row writes. The real edge paths
  # (picks, connects, relaunch, flips) are in settings_edge_test.exs.
  use ExUnit.Case, async: false

  alias Polianka.Records.{ReconcilerKit, Settings, Store}

  @topic "t1"
  @sid "se1"

  setup do
    store = ReconcilerKit.start_store(:event_store)
    Application.put_env(:polianka, Settings, store: store)
    on_exit(fn -> Application.delete_env(:polianka, Settings) end)
    %{store: store}
  end

  # an edge state the hook can read a row from
  defp edge_st(row, extra \\ %{}) do
    tab = :ets.new(:rows, [:set, :public])
    :ets.insert(tab, {@sid, row})
    Map.merge(%{topic: @topic, stab: tab}, extra)
  end

  defp wanted(store, kind \\ "session_settings", id \\ @sid), do: Store.get(store, kind, id, "wanted")

  describe "no runner" do
    test "a connect passes to the edge's own check, the hold timer releases as before" do
      st = edge_st(%{"model" => "opus"})
      assert Settings.on_connected(st, nil, @sid, {self(), make_ref()}) == :pass
      refute Settings.keep_hold?(@sid, make_ref())
    end
  end

  describe "records" do
    test "writers: Lili for web and CLI, the manager by its session, hub otherwise" do
      assert Settings.writer(%{"actor" => "human"}) == "lili"
      assert Settings.writer(%{}) == "lili"
      assert Settings.writer(%{"actor" => "cli"}) == "lili"
      assert Settings.writer(%{"actor" => "manager", "by" => "m1"}) == "manager:m1"
      assert Settings.writer(%{"actor" => "manager"}) == "hub"
      assert Settings.writer(%{"actor" => "polianka"}) == "hub"
    end

    test "a pick is a wanted version, the row is not written by the command", %{store: store} do
      st = edge_st(%{"model" => "a/opus", "status" => "stopped"})
      row = %{"status" => "stopped"}

      assert {:handled, %{"accepted" => true, "applies" => "next_start", "record_version" => 1}} =
               Settings.pick(st, %{"actor" => "human"}, @sid, row, %{"model" => "a/haiku"})

      assert {:handled, %{"applies" => "now", "record_version" => 2}} =
               Settings.pick(st, %{"actor" => "manager", "by" => "m1"}, @sid, %{"status" => "live"}, %{
                 "thinking" => "low"
               })

      w = wanted(store)
      assert %{version: 2, writer: "manager:m1"} = w
      # merge: the model stays, a picked_at is stamped
      assert %{"model" => "a/haiku", "thinking" => "low", "picked_at" => at} = w.data
      assert is_integer(at)
    end

    test "row writes of access / settings / autonomy are wanted versions with the command's writer", %{store: store} do
      st = edge_st(%{"model" => "opus"})
      c = %{"session" => @sid, "actor" => "manager", "by" => "m1"}

      Settings.around("set_access", c, st, fn ->
        Settings.row_written(st, @sid, %{"access" => %{"write" => ["a"]}, "status" => "live"})
        {%{"accepted" => true}, st}
      end)

      assert %{version: 1, writer: "manager:m1", reason: "set_access", data: %{"access" => %{"write" => ["a"]}}} =
               wanted(store)

      # outside a command (an internal writer): hub
      Settings.row_written(st, @sid, %{"autonomy" => "high"})
      assert %{version: 2, writer: "hub", data: %{"access" => _, "autonomy" => "high"}} = wanted(store)
    end

    test "a topic patch backfills the topic's settings on its first record, then merges", %{store: store} do
      st = edge_st(%{}, %{topic_settings: %{@topic => %{"auto_relaunch" => true, "llm_ranking" => false}}})
      c = %{"args" => %{"patch" => %{"auto_relaunch" => true}}}
      Settings.around("topic_settings", c, st, fn -> {%{"accepted" => true, "topic" => @topic}, st} end)

      assert %{version: 1, writer: "lili", data: %{"auto_relaunch" => true, "llm_ranking" => false}} =
               wanted(store, "topic_settings", @topic)

      Settings.around("set_autonomy", %{}, st, fn ->
        {%{"accepted" => true, "topic" => @topic, "level" => "high"}, st}
      end)

      assert %{version: 2, data: %{"autonomy" => "high", "llm_ranking" => false}} =
               wanted(store, "topic_settings", @topic)

      assert {:ok, %{version: 3, data: %{"watches_paused" => true}}} = Settings.pause_watches(@topic, "hub", true)
    end

    test "a failing records write never changes the command's reply", %{store: store} do
      st = edge_st(%{"model" => "opus"})
      Application.put_env(:polianka, Settings, store: store)
      reply = %{"accepted" => true, "topic" => @topic}
      bad = %{"args" => %{"patch" => :not_a_map}}
      assert {^reply, ^st} = Settings.around("topic_settings", bad, st, fn -> {reply, st} end)
    end
  end
end
