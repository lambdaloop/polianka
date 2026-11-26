defmodule Polianka.CodegenRoundtripTest do
  @moduledoc """
  Phase 0 acceptance: the generated codecs accept and round-trip what the TS
  stack actually wrote. Fixtures are the event payloads in the hub.db copy
  (var/import/hub.db, never the live file); up to @per_type recent rows per
  catalogued type.
  """
  use ExUnit.Case, async: true
  alias Polianka.Protocol
  alias Polianka.Protocol.Generated

  @db Path.expand("../var/import/hub.db", __DIR__)
  @per_type 300

  test "codegen is up to date with priv/protocol/schemas" do
    {drop, _} = Code.eval_file(Path.expand("../codegen/drop.exs", __DIR__))
    src = System.get_env("POLIANKA_SCHEMAS") || Path.expand("../priv/protocol/schemas", __DIR__)
    {bundle, gen} = Mix.Tasks.Polianka.Gen.build(src, drop)
    assert File.read!(Path.expand("../priv/protocol/bundle.json", __DIR__)) == bundle
    assert File.read!(Path.expand("../lib/polianka/protocol/generated.ex", __DIR__)) == gen
  end

  test "§4.2 drops are gone from the catalog and op table" do
    for t <- Generated.dropped_events(), do: refute(Map.has_key?(Generated.events(), t))
    for o <- Generated.dropped_ops(), do: refute(Map.has_key?(Generated.ops(), o))
    assert Map.has_key?(Generated.events(), "turn.ended")
    assert Map.has_key?(Generated.ops(), "rpc")
  end

  test "validator rejects malformed payloads" do
    assert {:error, _} = Protocol.validate_event("turn.ended", "not an object")
    assert {:error, _} = Protocol.validate_event("claim.changed", %{})
  end

  test "upcasters fix each drift seen in the TS rows" do
    alias Polianka.Protocol.Upcast, as: U
    assert %{"tools_used" => []} = U.upcast("turn.ended", %{"outcome" => "ok", "tools_used" => %{}})

    assert %{"actor" => "auto"} =
             p = U.upcast("session.paused", %{"actor" => nil, "via" => nil, "reason" => "root_exit"})

    refute Map.has_key?(p, "via")

    assert %{"kind" => "file", "orig_kind" => "ref"} =
             hd(
               U.upcast("ledger.appended", %{"entry" => %{"links" => [%{"kind" => "ref", "ref" => "x"}]}})["entry"][
                 "links"
               ]
             )

    assert %{"tool" => ""} = U.upcast("guard.decision", %{"tool" => nil})
    assert %{"method" => "input", "orig_method" => "custom"} = U.upcast("ui.dialog_opened", %{"method" => "custom"})
    v2 = %{"tools_used" => %{}}
    assert U.upcast("turn.ended", v2, 2) == v2
  end

  # default run: the 10 newest rows per type; `--include slow` checks @per_type
  unless File.exists?(@db), do: @tag(skip: "no hub.db copy at #{@db} (decompress a backup there to run)")

  test "the newest rows of every catalogued event type validate and round-trip" do
    check_copy(10)
  end

  @tag :slow
  @tag timeout: 300_000
  test "every catalogued event type in the hub.db copy validates and round-trips" do
    check_copy(@per_type)
  end

  defp check_copy(per_type) do
    if not File.exists?(@db), do: flunk("missing #{@db}: decompress a hub.db backup there")
    {:ok, conn} = Exqlite.Sqlite3.open(@db, mode: :readonly)

    results =
      for {type, %{payload: def}} <- Generated.events() do
        rows =
          q(conn, "SELECT payload FROM events WHERE type = ?1 ORDER BY rowid DESC LIMIT #{per_type}", [type])

        bad =
          for [json] <- rows,
              reason = roundtrip(type, def, json),
              reason != nil,
              do: reason

        {type, length(rows), bad}
      end

    Exqlite.Sqlite3.close(conn)
    failing = for {t, n, bad} <- results, bad != [], do: {t, n, length(bad), hd(bad)}
    checked = results |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    IO.puts("roundtrip: #{checked} payloads over #{length(results)} types, #{length(failing)} failing types")
    assert checked > 0
    assert failing == [], "failing types: " <> inspect(failing, pretty: true, limit: :infinity, printable_limit: 300)
  end

  # TS rows are event version 1: upcast first (spec §6.3), then validate.
  defp roundtrip(type, def, json) do
    up = json |> JSON.decode!() |> then(&Polianka.Protocol.Upcast.upcast(type, &1, 1)) |> JSON.encode!()

    with {:ok, t} <- Protocol.decode(def, up),
         {:ok, out} <- Protocol.encode(def, t),
         {:ok, t2} <- Protocol.decode(def, out) do
      if t2 == t, do: nil, else: "not equal after round trip"
    else
      {:error, r} -> r
    end
  end

  defp q(conn, sql, args) do
    {:ok, st} = Exqlite.Sqlite3.prepare(conn, sql)
    :ok = Exqlite.Sqlite3.bind(st, args)
    {:ok, rows} = Exqlite.Sqlite3.fetch_all(conn, st)
    Exqlite.Sqlite3.release(conn, st)
    rows
  end
end
