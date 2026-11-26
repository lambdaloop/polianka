defmodule Polianka.Events.ParityTest do
  @moduledoc """
  Step 21 parity on real data: events of a core.db copy (the scrubbed export of the copy) go through the
  authoritative link path (Client -> websocket -> Core -> EventStore) while `Events.Shadow` holds the rows
  the direct path (`Topic.Writer`) would write. Zero mismatches (ids, order, payload) is the gate for removing
  the flag. Never run on live data.

      PARITY_EVENTS=/path/events.scrubbed.jsonl PARITY_N=5000 \\
        mix test test/events/parity_test.exs --only real_copy

  The report lines go to var/parity/events.jsonl (`PARITY_EVENTS_OUT` overrides).
  """
  use ExUnit.Case, async: false
  @moduletag :real_copy
  @moduletag timeout: 600_000
  alias Polianka.EdgeLink.{Client, Core}
  alias Polianka.Events.Shadow
  alias Polianka.EventStore
  alias Polianka.Topic.HostAuth
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  test "real events through the link path match the rows the direct path would write" do
    src = System.get_env("PARITY_EVENTS") || flunk("PARITY_EVENTS: path of the scrubbed core.db copy export")
    n = String.to_integer(System.get_env("PARITY_N", "5000"))
    out = System.get_env("PARITY_EVENTS_OUT") || Path.expand("var/parity/events.jsonl")
    dir = Fixtures.tmp_dir!("pe_parity")
    store = Polianka.EventStore

    {:ok, _} =
      start_supervised({EventStore, path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off, lock_wait: 5_000}, id: store)

    old = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(old, :store_name, store))
    Application.put_env(:polianka, :ext_hosts, %{"tok1" => "edge1"})
    HostAuth.reload()

    on_exit(fn ->
      Application.put_env(:polianka, Polianka.Topic, old)
      Application.delete_env(:polianka, :ext_hosts)
      HostAuth.reload()
    end)

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    core = :"par_core_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Core, name: core, store: store}, id: core)
    plug = {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 30_000]}
    {:ok, web} = Bandit.start_link(plug: plug, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(web)

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    cname = :"par_cl_#{System.unique_integer([:positive])}"
    {:ok, cl} = Client.start_link(name: cname, url: "ws://127.0.0.1:#{port}/ws/edge", token: "tok1", edge: "edge1", db: Path.join(dir, "edge.db"), ping_ms: 1_000, dead_ms: 10_000)
    Process.unlink(cl)
    on_exit(fn -> if Process.alive?(cl), do: GenServer.stop(cl) end)
    until(fn -> Client.status(cname).up end)

    File.rm(out)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    shadow = :"par_shadow_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Shadow, name: shadow, out: out, tick: false})

    tag = System.unique_integer([:positive])

    for {l, i} <- src |> File.stream!() |> Stream.take(n) |> Stream.with_index() do
      row = Jason.decode!(l)
      k = rem(i, 8)
      topic = "par-#{tag}-#{k}"
      ev = %{"id" => "real-#{tag}-#{i}", "type" => row["type"], "payload" => row["payload"] || %{}}
      Shadow.expect(topic, "s#{k}", "edge1", ev, shadow)
      {:ok, _} = Client.publish(cname, "s#{k}", topic, ev)
    end

    # Client.publish returns at the outbox ack: wait until core has committed everything
    until(fn -> committed(store, tag) >= n end, 60_000)
    :ok = Shadow.settle(shadow, 120_000)
    lines = out |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    expected = lines |> Enum.map(& &1["expected"]) |> Enum.sum()
    mism = lines |> Enum.map(& &1["mismatches"]) |> Enum.sum()
    IO.puts("parity on #{expected} real events over #{length(lines)} topics: #{mism} mismatches")
    assert expected == n
    assert mism == 0
  end

  defp committed(store, tag) do
    Enum.sum(
      for k <- 0..7 do
        {:ok, rows} = Polianka.EventStore.Reader.read(store, "par-#{tag}-#{k}", 0, 100_000)
        length(rows)
      end
    )
  end

  defp until(f, ms \\ 10_000) do
    cond do
      f.() -> :ok
      ms <= 0 -> flunk("condition not met")
      true -> Process.sleep(20); until(f, ms - 20)
    end
  end
end
