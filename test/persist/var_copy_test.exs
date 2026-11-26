defmodule Polianka.Persist.VarCopyTest do
  @moduledoc """
  The var/ tree an older node left behind (one JSON file per grant set, project roots, broker request, root
  and actions queue, session and watch wake): after the lazy migrate every kind decodes, nothing is lost, the
  old files are kept as `.migrated-<date>` and a second read changes nothing.

  The tree is not hand-written. The real writers (`Grants.rebuild/2`, `ProjectRoots.record/3`, the root and
  actions save, `Session.Server.Persist.write_state/2`, `WakeRows.save/4`) write their rows, and each row's
  bytes become the legacy file, so the fixture has exactly the shape and encoding the code produces today.

  A real sanitized copy of a var dir runs too, when `VAR_COPY` names a COPY (never the live dir):

      VAR_COPY=/path/to/var-copy mix test test/persist/var_copy_test.exs --only real_copy
  """
  use ExUnit.Case, async: true
  alias Polianka.Broker.Grants
  alias Polianka.Persist
  alias Polianka.Persist.Db
  alias Polianka.ProjectRoots

  @moduletag :tmp_dir

  # the legacy file name patterns and their kinds, as the old node laid them out
  @layout [
    {"broker_grants.json", :broker_grants},
    {"project_roots.json", :project_roots},
    {"root.json", :root_state},
    {"actions.json", :actions_state},
    {"broker/*.json", :broker_request},
    {"home/polianka-session.*.json", :session_state},
    {"watches/*/wake.*.json", :watch_wake}
  ]

  setup %{tmp_dir: d} do
    src = Path.join(d, "src")
    legacy = Path.join(d, "legacy")
    written = write_with_real_writers(src)
    :ok = Db.flush()
    copy_rows_as_files(written, src, legacy)
    {:ok, src: src, legacy: legacy, written: written}
  end

  defp write_with_real_writers(src) do
    File.mkdir_p!(Path.join(src, "home"))
    File.mkdir_p!(Path.join(src, "broker"))

    rows = [
      %{"id" => "g1", "grant" => %{"id" => "g1", "scope" => %{"kind" => "path", "path" => "/p"}}, "state" => "open"}
    ]

    grants = Grants.rebuild(rows, Path.join(src, "broker_grants.json"))
    roots = ProjectRoots.record("topic1", ["/p"], Path.join(src, "project_roots.json"))

    :ok = Persist.put(:broker_request, Path.join(src, "broker/r1.json"), %{"id" => "r1", "state" => "done"})

    root_file = Path.join(src, "root.json")

    _ =
      Polianka.Root.Server.Base.save(%{
        file: root_file,
        topic: "topic1",
        wr: nil,
        q: %{pending: [%{"id" => "q1"}], inflight: []},
        root_sid: "s1",
        wakes: [],
        obl: [],
        ledger: [],
        view: %{},
        held: [],
        watch: %{attempts: %{}},
        resume: nil
      })

    st = %{
      file: Path.join(src, "actions.json"),
      runs: [],
      queued: [%{"key" => "k1"}],
      cards: %{},
      grant_uses: %{},
      keys: []
    }

    _ = Polianka.Actions.Ctx.save_sync(st)

    for id <- ["s1", "s2"] do
      d = %{
        id: id,
        jsid: "session_" <> id,
        home: Path.join(src, "home"),
        follow_ups: :queue.from_list(["next"]),
        turns: 1,
        bg: [],
        seen_cmds: ["c1", "c2"]
      }

      :ok = Polianka.Session.Server.Persist.write_state(d)
    end

    cfg = %{topic: "topic1", dir: Path.join(src, "watches/topic1")}
    cmd = %{"id" => "w1", "text" => "wake"}
    :ok = Polianka.Watches.WakeRows.save(cfg, cmd, "owner", [%{id: "i1", kind: "pr", wid: "w", at: 1}])
    %{grants: grants, roots: roots}
  end

  # the old node kept each row as a file of the same bytes: write them out under `legacy`
  defp copy_rows_as_files(_written, src, legacy) do
    for {_glob, kind} <- @layout, key <- keys(src, kind) do
      {:ok, {_v, body}} = Db.get(kind, key)
      dest = Path.join(legacy, Path.relative_to(key, src))
      File.mkdir_p!(Path.dirname(dest))
      File.write!(dest, body)
    end
  end

  # this test's rows: every key of the kind under its own tmp tree
  defp keys(src, kind) do
    case Db.list(kind) do
      {:ok, ks} -> Enum.filter(ks, &String.starts_with?(&1, src <> "/"))
      _ -> []
    end
  end

  test "the real writers produced a row for every layout entry", %{src: src} do
    for {glob, kind} <- @layout do
      assert keys(src, kind) != [], "no #{kind} row from the real writer (#{glob})"
    end
  end

  test "every kind decodes after migrate and nothing is lost", %{legacy: l, written: w} do
    assert Persist.get(:broker_grants, Path.join(l, "broker_grants.json")) == w.grants
    assert Persist.get(:project_roots, Path.join(l, "project_roots.json")) == w.roots
    assert [req] = Persist.list(:broker_request, Path.join(l, "broker"))
    assert %{"id" => "r1", "state" => "done"} = Persist.get(:broker_request, req)
    assert %{"pending" => [%{"id" => "q1"}], "root_sid" => "s1"} = Persist.get(:root_state, Path.join(l, "root.json"))
    assert %{"queued" => [%{"key" => "k1"}]} = Persist.get(:actions_state, Path.join(l, "actions.json"))

    sessions = Persist.list(:session_state, Path.join(l, "home"))
    assert Enum.map(sessions, &Path.basename/1) == ["polianka-session.s1.json", "polianka-session.s2.json"]

    assert %{"jsid" => "session_s1", "seen_cmds" => ["c1", "c2"], "follow_ups" => ["next"]} =
             Persist.get(:session_state, hd(sessions))

    wake_dir = Path.join(l, "watches/topic1")
    assert [wake] = Persist.list(:watch_wake, wake_dir)

    assert %{"cmd" => %{"id" => "w1"}, "owner" => "owner", "items" => [%{"id" => "i1"}]} =
             Persist.get(:watch_wake, wake)
  end

  test "old files are renamed, kept, and a second read is a no-op", %{legacy: l} do
    f = Path.join(l, "root.json")
    first = Persist.get(:root_state, f)
    assert first != %{}
    refute File.exists?(f)
    [kept] = Path.wildcard(f <> ".migrated-*")
    assert Persist.get(:root_state, f) == first
    assert Path.wildcard(f <> ".migrated-*") == [kept]
  end

  test "the migrated state survives a grants record round trip", %{legacy: l} do
    f = Path.join(l, "broker_grants.json")
    assert %{"g1" => %{"state" => "open"}} = Persist.get(:broker_grants, f)
    g = Grants.record(f, %{"op" => "revoked", "grant" => "g1"})
    assert g["g1"]["state"] == "revoked"
  end

  @tag :real_copy
  test "a real var copy (VAR_COPY) decodes for every kind it has", %{tmp_dir: d} do
    copy = System.fetch_env!("VAR_COPY")
    refute String.contains?(copy, "/live"), "VAR_COPY must be a copy, not the live dir"
    work = Path.join(d, "var")
    File.cp_r!(copy, work)

    found =
      for {glob, kind} <- @layout, f <- Path.wildcard(Path.join(work, glob)) do
        v = Persist.get(kind, f)
        assert v != Persist.kind!(kind).default, "#{kind} #{f} decoded to the default"
        kind
      end

    assert found != [], "no known var file in #{copy}"
  end
end
