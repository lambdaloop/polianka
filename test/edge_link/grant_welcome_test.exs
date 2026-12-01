defmodule Polianka.EdgeLinkGrantWelcomeTest do
  @moduledoc "Step 31 items 1-2: the register welcome's grant snapshot (off the core process, per edge)."
  use ExUnit.Case, async: false
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "pe-gw-#{System.os_time(:nanosecond)}-#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(dir)

    {:ok, store} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: :off,
        disk_ms: :off,
        backup_hour: :off,
        lock_wait: 2_000
      )

    on_exit(fn -> File.rm_rf(dir) end)
    Map.merge(ctx, %{store: store, dir: dir})
  end

  defp created(gid, topic),
    do: %{
      "type" => "grant.changed",
      "payload" => %{
        "op" => "created",
        "grant" => gid,
        "class" => "jobs",
        "scope" => %{"topic" => topic, "pattern" => "p"}
      }
    }

  defp hello(edge, native \\ true),
    do: %{
      "type" => "topic.hello",
      "payload" => %{"host" => edge, "edge" => edge, "native" => native, "topic" => %{"id" => "x"}}
    }

  defp ids(rows), do: rows |> Enum.map(& &1["id"]) |> Enum.sort()

  defp start_core(ctx) do
    name = {:via, Registry, {Polianka.Registry, {:core_gw, make_ref()}}}
    {:ok, _} = Core.start_link(name: name, store: ctx.store)
    name
  end

  defmodule SlowQ do
    @moduledoc "EventStore proxy: delays the grant-log queries by `delay` ms (off its own loop) and counts the rows they return."
    use GenServer
    def start_link(real), do: GenServer.start_link(__MODULE__, real)
    def set(p, ms), do: GenServer.call(p, {:__delay, ms})
    def rows(p), do: GenServer.call(p, :__rows)
    def init(real), do: {:ok, %{real: real, delay: 0, rows: 0}}
    def handle_call({:__delay, ms}, _, st), do: {:reply, :ok, %{st | delay: ms}}
    def handle_call(:__rows, _, st), do: {:reply, st.rows, st}

    def handle_call(msg, from, st) do
      inner = with {:dl, _, m} <- msg, do: m

      case inner do
        {:q, sql, _} when is_binary(sql) ->
          if sql =~ "grant.changed" do
            me = self()
            real = st.real
            delay = st.delay

            spawn(fn -> slow_q(me, real, delay, msg, from) end)

            {:noreply, st}
          else
            {:reply, GenServer.call(st.real, msg, 15_000), st}
          end

        _ ->
          {:reply, GenServer.call(st.real, msg, 15_000), st}
      end
    end

    def handle_info({:rows, n}, st), do: {:noreply, %{st | rows: st.rows + n}}

    defp slow_q(me, real, delay, msg, from) do
      Process.sleep(delay)
      r = GenServer.call(real, msg, 15_000)
      send(me, {:rows, row_count(r)})
      GenServer.reply(from, r)
    end

    defp row_count({:ok, rows}) when is_list(rows), do: length(rows)
    defp row_count(_), do: 0
  end

  # ---------------------------------------------------------------- item 1

  test "item 1: a register whose grant fold is slow does not block the core process", ctx do
    {:ok, _} = EventStore.append(ctx.store, "tg", Enum.map(1..50, &created("g#{&1}", "tg")))
    {:ok, slow} = SlowQ.start_link(ctx.store)
    SlowQ.set(slow, 500)
    core = start_core(%{ctx | store: slow})
    me = self()
    spawn(fn -> send(me, {:welcome, Core.register("edge1", me, core)}) end)

    # while the register waits on its snapshot, the core process keeps answering other calls
    worst =
      Enum.reduce(1..40, 0, fn _, worst ->
        t0 = System.monotonic_time(:millisecond)
        Core.command_status("none", core)
        Process.sleep(5)
        max(worst, System.monotonic_time(:millisecond) - t0 - 5)
      end)

    assert_receive {:welcome, {:ok, %{grants: rows}}}, 30_000
    assert length(rows) == 50
    # a blocked core would show the 500 ms snapshot delay; under load noise a call can take ~200 ms
    assert worst < 300, "core blocked #{worst} ms behind a register"
  end

  test "item 1: a warm register reads only the events appended since, not the whole grant log", ctx do
    {:ok, _} = EventStore.append(ctx.store, "tg", Enum.map(1..5_000, &created("g#{&1}", "tg")))
    {:ok, slow} = SlowQ.start_link(ctx.store)
    core = start_core(%{ctx | store: slow})
    assert {:ok, %{grants: first}} = Core.register("edge1", self(), core)
    assert length(first) == 5_000
    # let the cache message land in core
    Process.sleep(200)
    before = SlowQ.rows(slow)

    {us, {:ok, %{grants: again}}} = :timer.tc(fn -> Core.register("edge1", self(), core) end)
    assert length(again) == 5_000
    assert SlowQ.rows(slow) == before, "a warm register re-read the grant log"
    assert us < 100_000, "warm register took #{div(us, 1000)} ms"

    # a grant published after the cache was built is in the next welcome, and only it is read
    {:ok, _} = EventStore.append(ctx.store, "tg", [created("late", "tg")])
    assert {:ok, %{grants: rows}} = Core.register("edge1", self(), core)
    assert "late" in ids(rows) and length(rows) == 5_001
    Process.sleep(50)
    assert SlowQ.rows(slow) - before == 1
  end

  # ---------------------------------------------------------------- item 2

  test "item 2: the welcome carries only the grants of topics the edge serves", ctx do
    {:ok, _} = EventStore.append(ctx.store, "ta", [hello("edge1"), created("ga", "ta")])
    {:ok, _} = EventStore.append(ctx.store, "tb", [hello("edge2"), created("gb", "tb")])
    # a topic with no hello (unhosted) and a non-native one go to every edge, so no grant is lost
    {:ok, _} = EventStore.append(ctx.store, "tc", [created("gc", "tc")])
    {:ok, _} = EventStore.append(ctx.store, "td", [hello("edge2", false), created("gd", "td")])

    {:ok, _} =
      EventStore.append(ctx.store, "tg", [
        %{
          "type" => "grant.changed",
          "payload" => %{"op" => "created", "grant" => "gall", "class" => "jobs", "scope" => %{"pattern" => "p"}}
        }
      ])

    core = start_core(ctx)
    assert {:ok, %{grants: r1}} = Core.register("edge1", self(), core)
    assert {:ok, %{grants: r2}} = Core.register("edge2", self(), core)
    assert ids(r1) == ["ga", "gc", "gd", "gall"] |> Enum.sort()
    assert ids(r2) == ["gb", "gc", "gd", "gall"] |> Enum.sort()
  end
end
