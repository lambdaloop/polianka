defmodule Polianka.TopicTest do
  use ExUnit.Case, async: false

  alias Polianka.Topic
  alias Polianka.Topic.Ingest

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    dir = Path.join(System.tmp_dir!(), "pe_topic_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :topic_test_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    {:ok, []}
  end

  setup ctx do
    topic = "t_#{ctx.test |> to_string() |> :erlang.md5() |> Base.encode16(case: :lower) |> binary_part(0, 12)}"
    {:ok, topic: topic}
  end

  defp events(topic) do
    {:ok, l} = Polianka.EventStore.read(:topic_test_store, topic, 0, 10_000)
    l
  end

  defp eventually(f, n \\ 50) do
    if f.() do
      true
    else
      if n == 0,
        do: flunk("condition not met"),
        else:
          (
            Process.sleep(20)
            eventually(f, n - 1)
          )
    end
  end

  # ------------------------------------------------------------------ Ingest

  test "ingest acks the contiguous high and declares old gaps" do
    s = Ingest.new() |> Ingest.note(1, 0) |> Ingest.note(2, 0) |> Ingest.note(4, 0) |> Ingest.note(2, 0)
    assert Ingest.contiguous_high(s) == 2
    assert {^s, nil} = Ingest.declare_gap(s, 10, 1000)
    {s, gap} = Ingest.declare_gap(s, 1000, 1000)
    assert gap == {3, 3}
    assert Ingest.contiguous_high(s) == 4
    assert s.gap_since == nil
  end

  # ------------------------------------------------------------------ Server

  test "hub appends fold into the projection and survive a restart", %{topic: t} do
    {:ok, _} = Topic.ensure_started(t)

    {:ok, [s1, s2]} =
      Topic.append(t, [
        %{type: "ledger.appended", payload: %{"entry" => %{"id" => "l1"}}},
        %{"type" => "report.updated", "payload" => %{}}
      ])

    assert s2 == s1 + 1
    assert [%{"type" => "ledger.appended", "origin" => "hub", "seq" => ^s1, "class" => _}, _] = events(t)

    pid = Topic.whereis(t)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    eventually(fn -> Topic.whereis(t) not in [nil, pid] end)
    assert length(events(t)) == 2
    assert {:ok, %{seq: ^s2}} = Topic.info(t)
  end

  test "calls on a missing topic return :no_topic" do
    assert {:error, :no_topic} = Topic.info("t_nope")
  end

  test "restart budget marks a crash-looping topic errored", %{topic: t} do
    for i <- 1..6, do: Topic.note_start(t, i)
    assert Topic.errored?(t)
    assert {:error, :errored} = Topic.ensure_started(t)
    Topic.clear_errored(t)
    assert {:ok, _} = Topic.ensure_started(t)
  end

  test "a crash-looping topic is retried after the cool-down", %{topic: t} do
    for i <- 1..6, do: Topic.note_start(t, i)
    %{at_ms: at} = Topic.errored(t)
    assert Topic.errored(t, at + 1_000)
    assert Topic.errored(t, at + 400_000) == nil
    refute Topic.errored?(t)
    assert {:ok, _} = Topic.ensure_started(t)
  end

  test "82: mark_seen stores the last seen rowid per session", %{topic: t} do
    {:ok, _} = Topic.ensure_started(t)
    assert {:ok, %{"prev" => nil, "seen" => s1}} = Topic.call(t, {:mark_seen, "s_root"}, 5_000)
    assert {:ok, %{"prev" => ^s1}} = Topic.call(t, {:mark_seen, "s_root"}, 5_000)
    assert {:ok, %{"prev" => nil}} = Topic.call(t, {:mark_seen, "s_other"}, 5_000)
  end

  test "a topic.hello with a native edge routes commands, a plain hello clears it", %{topic: t} do
    {:ok, _} = Topic.ensure_started(t)

    {:ok, _} =
      Topic.append(t, [
        %{"type" => "topic.hello", "payload" => %{"host" => "edge-a", "native" => true, "edge" => "edge-a"}}
      ])

    assert %{native: "edge-a", host: "edge-a"} = :sys.get_state(Topic.whereis(t))
    {:ok, _} = Topic.append(t, [%{"type" => "topic.hello", "payload" => %{"host" => "edge-a"}}])
    assert %{native: nil, host: "edge-a"} = :sys.get_state(Topic.whereis(t))
    refute Map.has_key?(:sys.get_state(Topic.whereis(t)), :conn)
  end

  defmodule DownStore do
    @moduledoc "A store that is still starting: every read fails."
    def checkpoint_get(_, _), do: nil
    def read(_, _, _, _), do: {:error, :timeout}
    def checkpoint_put(_, _, _, _), do: raise("must not checkpoint")
  end

  defmodule CkptDownStore do
    def checkpoint_get(_, _), do: {:error, :starting}
    def read(_, _, _, _), do: {:ok, []}
  end

  test "S4: a store read error at replay is an init failure, never an empty stream", %{topic: topic} do
    cfg = Application.get_env(:polianka, Polianka.Topic)
    on_exit(fn -> Application.put_env(:polianka, Polianka.Topic, cfg) end)
    Process.flag(:trap_exit, true)

    for mod <- [DownStore, CkptDownStore] do
      Application.put_env(:polianka, Polianka.Topic, Keyword.put(cfg, :store, mod))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:store_unavailable, _}} = Polianka.Topic.Server.start_link(topic: topic <> inspect(mod))
        end)

      assert log =~ "replay failed"
    end
  end
end
