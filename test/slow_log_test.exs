defmodule Polianka.SlowLogTest do
  use ExUnit.Case, async: false
  alias Polianka.SlowLog

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-slow-#{System.unique_integer([:positive])}")
    name = :"slow_log_#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir, name: name}
  end

  defp lines(f),
    do:
      (case File.read(f) do
         {:ok, s} -> s |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
         _ -> []
       end)

  test "only calls over their threshold are logged and counted", %{dir: dir, name: name} do
    start_supervised!({SlowLog, dir: dir, name: name})
    :telemetry.execute([:polianka, :guard, :gate], %{us: 49_000}, %{kind: :plain})
    :telemetry.execute([:polianka, :guard, :gate], %{us: 51_000}, %{kind: :tracked})
    :telemetry.execute([:polianka, :store, :commit], %{us: 499_000, reqs: 1}, %{})
    :telemetry.execute([:polianka, :store, :commit], %{us: 600_000, reqs: 3}, %{})
    :telemetry.execute([:polianka, :git], %{ms: 1_999}, %{cmd: "status", status: 0})
    :telemetry.execute([:polianka, :git], %{ms: 2_500}, %{cmd: "worktree", status: 0})
    :telemetry.execute([:polianka, :turn_call], %{ms: 900}, %{call: :send_message})
    :telemetry.execute([:polianka, :turn_call], %{ms: 1_200}, %{call: :send_message})
    SlowLog.sync(name)

    assert Map.take(SlowLog.counts(name), [:gate, :commit, :git, :turn_call]) == %{
             gate: 1,
             commit: 1,
             git: 1,
             turn_call: 1
           }

    ls = lines(Path.join(dir, "slow.log"))
    assert Enum.map(ls, & &1["kind"]) == ~w(gate commit git turn_call)
    assert Enum.map(ls, & &1["ms"]) == [51.0, 600.0, 2500.0, 1200.0]
    assert Enum.map(ls, & &1["threshold_ms"]) == [50, 500, 2000, 1000]
    assert hd(ls)["meta"] == %{"kind" => "tracked"}
    assert Enum.at(ls, 2)["meta"] == %{"cmd" => "worktree", "status" => 0}
  end

  test "real turn-path call: a slow Session.Server call emits :turn_call", %{dir: dir, name: name} do
    start_supervised!({SlowLog, dir: dir, name: name, thresholds: %{turn_call: -1}})
    # no such session: the call exits, the duration is still reported
    catch_exit(Polianka.Session.Server.answer("no-such-session-#{name}", "x"))
    SlowLog.sync(name)
    assert SlowLog.counts(name).turn_call == 1

    assert [%{"kind" => "turn_call", "meta" => %{"call" => "answer", "session" => "no-such-session-" <> _}}] =
             lines(Path.join(dir, "slow.log"))
  end

  test "LiveView, page-read and topic-rows events are logged with slim metadata", %{dir: dir, name: name} do
    start_supervised!({SlowLog, dir: dir, name: name})
    ms = fn n -> System.convert_time_unit(n, :millisecond, :native) end
    sock = %Phoenix.LiveView.Socket{view: PoliankaWeb.HomeLive}
    # call our handler directly: Phoenix's own LiveView logger cannot handle a bare socket
    ctx = :persistent_term.get({SlowLog, name})

    for e <- [
          [:phoenix, :live_view, :mount, :stop],
          [:phoenix, :live_view, :handle_event, :stop],
          [:phoenix, :live_component, :handle_event, :stop]
        ],
        do: assert(Enum.any?(:telemetry.list_handlers(e), &(&1.id == {SlowLog, name})))

    lv = fn ev, m, meta -> SlowLog.handle_event(ev, m, meta, ctx) end
    lv.([:phoenix, :live_view, :mount, :stop], %{duration: ms.(150)}, %{socket: sock, params: %{}})
    lv.([:phoenix, :live_view, :mount, :stop], %{duration: ms.(250)}, %{socket: sock, params: %{}})

    lv.([:phoenix, :live_view, :handle_event, :stop], %{duration: ms.(300)}, %{
      socket: sock,
      event: "click",
      params: %{}
    })

    lv.([:phoenix, :live_component, :handle_event, :stop], %{duration: ms.(300)}, %{
      socket: sock,
      component: PoliankaWeb.Foo,
      event: "save",
      params: %{}
    })

    :telemetry.execute([:polianka, :topic, :rows], %{us: 40_000}, %{topic: "t1", table: :cards})
    :telemetry.execute([:polianka, :topic, :rows], %{us: 60_000}, %{topic: "t1", table: :cards})
    SlowLog.sync(name)
    c = SlowLog.counts(name)
    assert {c.lv_mount, c.lv_event, c.lc_event, c.topic_rows} == {1, 1, 1, 1}
    ls = lines(Path.join(dir, "slow.log"))
    assert Enum.map(ls, & &1["kind"]) == ~w(lv_mount lv_event lc_event topic_rows)
    assert Enum.map(ls, & &1["threshold_ms"]) == [200, 200, 200, 50]

    assert Enum.map(ls, & &1["meta"]) == [
             %{"view" => "Elixir.PoliankaWeb.HomeLive"},
             %{"view" => "Elixir.PoliankaWeb.HomeLive", "event" => "click"},
             %{"view" => "Elixir.PoliankaWeb.HomeLive", "event" => "save", "component" => "Elixir.PoliankaWeb.Foo"},
             %{"topic" => "t1", "table" => "cards"}
           ]
  end

  defmodule SlowRead do
    def slow(n),
      do:
        (
          Process.sleep(n)
          {:ok, n}
        )
  end

  test "a slow Pages.read / Data.read span is logged with the read name", %{dir: dir, name: name} do
    start_supervised!({SlowLog, dir: dir, name: name, thresholds: %{page_read: 20}})
    prev = Application.get_env(:polianka, :test_web_read)
    Polianka.Config.put_test(:test_web_read, SlowRead)

    on_exit(fn ->
      if prev,
        do: Polianka.Config.put_test(:test_web_read, prev),
        else: Polianka.Config.delete_test(:test_web_read)
    end)

    assert {:ok, 1} = PoliankaWeb.HomeLive.Pages.read(:slow, [1])
    assert {:ok, 40} = PoliankaWeb.HomeLive.Pages.read(:slow, [40])
    assert {:ok, 40} = PoliankaWeb.Components.Data.read(:slow, [40])
    SlowLog.sync(name)
    assert SlowLog.counts(name).page_read == 2
    assert [%{"kind" => "page_read", "meta" => m1}, %{"meta" => m2}] = lines(Path.join(dir, "slow.log"))
    assert m1 == %{"read" => "slow", "via" => "pages"}
    assert m2 == %{"read" => "slow", "via" => "data"}
  end

  test "rotates at max_bytes and keeps 2 old files", %{dir: dir, name: name} do
    start_supervised!({SlowLog, dir: dir, name: name, max_bytes: 1_000})
    for i <- 1..60, do: :telemetry.execute([:polianka, :git], %{ms: 3_000 + i}, %{cmd: "fetch", status: 0})
    SlowLog.sync(name)
    assert SlowLog.counts(name).git == 60
    files = File.ls!(dir) |> Enum.sort()
    assert files == ~w(slow.log slow.log.1 slow.log.2)
    for f <- files, do: assert(File.stat!(Path.join(dir, f)).size <= 1_000)
    # newest entries are in slow.log, the oldest were dropped
    assert List.last(lines(Path.join(dir, "slow.log")))["ms"] == 3060.0
    all = Enum.flat_map(~w(slow.log.2 slow.log.1 slow.log), &lines(Path.join(dir, &1)))
    assert length(all) < 60
    assert Enum.map(all, & &1["ms"]) == Enum.sort(Enum.map(all, & &1["ms"]))
  end

  test "handlers detach when the log stops", %{dir: dir, name: name} do
    pid = start_supervised!({SlowLog, dir: dir, name: name})
    assert Enum.any?(:telemetry.list_handlers([:polianka, :git]), &(&1.id == {SlowLog, name}))
    stop_supervised!(SlowLog)
    refute Process.alive?(pid)
    refute Enum.any?(:telemetry.list_handlers([:polianka, :git]), &(&1.id == {SlowLog, name}))
  end
end
