defmodule Polianka.Persist.VarCopyTest do
  @moduledoc """
  A sanitized copy of a var/ tree (test/persist/var_copy): after the lazy migrate every kind decodes and
  every session, grant, request, project root, root queue and action queue entry is present, the old
  files are kept as `.migrated-<date>`, and a second read changes nothing.
  """
  use ExUnit.Case, async: true
  alias Polianka.Persist

  @moduletag :tmp_dir

  setup %{tmp_dir: d} do
    File.cp_r!(Path.join(__DIR__, "var_copy"), d)
    {:ok, d: d}
  end

  test "every kind decodes after migrate and nothing is lost", %{d: d} do
    assert %{"g1" => %{"state" => "open"}} = Persist.get(:broker_grants, Path.join(d, "broker_grants.json"))
    assert %{"topic1" => ["/p"]} = Persist.get(:project_roots, Path.join(d, "project_roots.json"))
    assert [req] = Persist.list(:broker_request, Path.join(d, "broker"))
    assert %{"id" => "r1"} = Persist.get(:broker_request, req)
    assert %{"queue" => [%{"id" => "q1"}], "cursor" => 7} = Persist.get(:root_state, Path.join(d, "root.json"))
    assert %{"queued" => [%{"key" => "k1"}]} = Persist.get(:actions_state, Path.join(d, "actions.json"))

    sessions = Persist.list(:session_state, Path.join(d, "home"))
    assert Enum.map(sessions, &Path.basename/1) == ["polianka-session.s1.json", "polianka-session.s2.json"]

    assert %{"jsid" => "session_x", "seen_cmds" => ["c1", "c2"], "follow_ups" => ["next"]} =
             Persist.get(:session_state, hd(sessions))
  end

  test "old files are renamed, kept, and a second read is a no-op", %{d: d} do
    f = Path.join(d, "root.json")
    first = Persist.get(:root_state, f)
    refute File.exists?(f)
    [kept] = Path.wildcard(f <> ".migrated-*")
    assert Persist.get(:root_state, f) == first
    assert Path.wildcard(f <> ".migrated-*") == [kept]
  end

  test "the migrated state survives a grants record round trip", %{d: d} do
    g = Polianka.Broker.Grants.record(Path.join(d, "broker_grants.json"), %{"op" => "revoked", "grant" => "g1"})
    assert g["g1"]["state"] == "revoked"
  end
end
