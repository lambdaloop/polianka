defmodule Polianka.Records.Kit.HubKitTest do
  # c13/c14: the presence (hub) and page (topic node) reconcilers under the shared reconciler kit.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.{Presence, Store}

  @states ~w(present away auto)

  @tag timeout: 600_000
  property("presence passes the reconciler kit", do: check_reconciler(presence()))

  @tag timeout: 600_000
  property("page passes the reconciler kit", do: check_reconciler(page()))

  # the fake root: the last presence applied per topic
  defp presence do
    %{
      reconciler: Presence,
      kinds: ["presence"],
      owner: "hub",
      setup: fn store ->
        {:ok, world} = Agent.start(fn -> %{} end)
        Process.put(:kit_world, world)

        apply = fn %{"args" => a} ->
          Agent.update(world, &Map.put(&1, a["topic"], a["state"]))
          {:ok, %{"accepted" => true}}
        end

        %{store: store, apply: apply}
      end,
      teardown: fn _ -> Agent.stop(Process.get(:kit_world)) end,
      write: fn ctx, slot, n ->
        {:ok, _} = Presence.want(ctx.store, "lili", "t#{slot}", Enum.at(@states, rem(n, 3)))
        {"presence", "t#{slot}"}
      end,
      check: fn ctx ->
        applied = Agent.get(Process.get(:kit_world), & &1)

        for {"presence", t} <- ctx.keys, w = Store.get(ctx.store, "presence", t, "wanted"), w.state != "ending" do
          assert applied[t] == w.data["forced"],
                 "#{t} applied #{inspect(applied[t])}, wanted v#{w.version} #{w.data["forced"]}"
        end
      end,
      effects: fn _ctx -> Agent.get(Process.get(:kit_world), & &1) end
    }
  end

  # a home that serves its pages at an address that moves with every write
  defp page do
    %{
      reconciler: Polianka.Pages.Reconciler,
      kinds: ["page"],
      owner: "node:t1",
      setup: fn store ->
        {:ok, addr} = Agent.start(fn -> "http://home:0" end)
        Process.put(:kit_addr, addr)
        %{store: store, address: fn -> Agent.get(addr, & &1) end}
      end,
      teardown: fn _ -> Agent.stop(Process.get(:kit_addr)) end,
      write: fn ctx, slot, n ->
        Agent.update(Process.get(:kit_addr), fn _ -> "http://home:#{n}" end)
        t = "t#{slot}"

        {:ok, _} =
          Store.want(ctx.store, "hub", "page", t, topic: t, owner: "node:t1", data: %{"serve" => "home", "n" => n})

        {"page", t}
      end,
      writer: "hub",
      # a stale read settles a page at the old address until the next sweep re-reads it (the production sweep is
      # 60 s): settle waits for the seen address to name the home's current address, then the check runs
      settled?: fn ctx, {"page", t} = key ->
        home = ctx.state.address.()

        Polianka.Records.ReconcilerKit.Property.settled?(ctx, key) and
          case Store.get(ctx.store, "page", t, "wanted") do
            %{state: "ending"} -> true
            _ -> match?(%{data: %{"address" => ^home}}, Store.get(ctx.store, "page", t, "seen"))
          end
      end,
      check: fn ctx ->
        addr = Agent.get(Process.get(:kit_addr), & &1)

        for {"page", t} <- ctx.keys, w = Store.get(ctx.store, "page", t, "wanted"), w.state != "ending" do
          s = Store.get(ctx.store, "page", t, "seen")
          # each write moves the address: the key written last (if still live) must name it, all must name one
          assert s.state == "ok" and is_binary(s.data["address"]), "#{t} seen #{inspect(s)}"

          if t == last_page(ctx),
            do: assert(s.data["address"] == addr, "#{t} serves #{s.data["address"]}, home is #{addr}")
        end
      end
    }
  end

  defp last_page(ctx) do
    ctx.keys
    |> Enum.map(fn {k, id} -> Store.get(ctx.store, k, id, "wanted") end)
    |> Enum.max_by(& &1.data["n"], fn -> %{id: nil} end)
    |> Map.get(:id)
  end
end
