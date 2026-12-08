defmodule Polianka.Records.Kit.GrantKitTest do
  # The shared reconciler property on the machine's `grant` reconciler, over a projection file in a tmp dir.
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Broker.Grants
  alias Polianka.Records.Store

  @owner "machine:h1"

  defp row(gid, n) do
    payload =
      Grants.created_payload(%{
        "grant" => gid,
        "class" => "access",
        "topic" => "t1",
        "scope" => %{"access" => %{"read" => ["/data/#{n}"]}}
      })

    Grants.reduce(%{}, %{"topic" => "t1", "payload" => payload})[gid]
  end

  # each slot a grant id; writes change its scope, every fourth one revokes it
  defp adapter do
    %{
      reconciler: Grants.Reconciler,
      kinds: ["grant"],
      owner: @owner,
      writer: "hub",
      setup: fn store ->
        dir = Path.join(System.tmp_dir!(), "kit-grants-#{System.unique_integer([:positive])}")
        File.mkdir_p!(dir)
        %{store: store, dir: dir, path: Path.join(dir, "broker_grants.json")}
      end,
      write: fn ctx, slot, n ->
        gid = "g#{slot}"
        data = Grants.record_data(row(gid, n))
        data = if rem(n, 4) == 3, do: Map.put(data, "state", "revoked"), else: data
        {:ok, _} = Store.want(ctx.store, "hub", "grant", gid, topic: "t1", owner: @owner, data: data)
        {"grant", gid}
      end,
      # GrantWithinWanted: no file row is open once its record was revoked or ended, and a closed row stays closed
      check: fn ctx ->
        file = Grants.load(ctx.state.path)

        for {"grant", gid} <- ctx.keys, w = Store.get(ctx.store, "grant", gid, "wanted") do
          closed? = w.state == "ending" or w.data["state"] == "revoked"
          row = file[gid]
          if closed?, do: assert(row["state"] != "open", "#{gid} open in the file after its revoke: #{inspect(row)}")

          if not closed? and row["state"] == "open",
            do: assert(Grants.row_key(row) == Grants.row_key(Grants.row(w)), "#{gid} file row is not the wanted one")
        end
      end,
      effects: fn ctx -> Grants.load(ctx.state.path) end
    }
  end

  property "grants pass the reconciler kit" do
    check_reconciler(adapter())
  end
end
