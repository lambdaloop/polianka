defmodule PoliankaWeb.HubSettingsTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias PoliankaWeb.HubSettings

  setup do
    dir = Path.join(System.tmp_dir!(), "hubsettings-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = Application.get_env(:polianka, HubSettings)
    Application.put_env(:polianka, HubSettings, path: Path.join(dir, "web_settings.json"))

    on_exit(fn ->
      if old, do: Application.put_env(:polianka, HubSettings, old), else: Application.delete_env(:polianka, HubSettings)
      File.rm_rf(dir)
    end)

    {:ok, dir: dir}
  end

  test "concurrent saves of different keys all survive" do
    1..40
    |> Enum.map(fn i ->
      Task.async(fn ->
        HubSettings.update("k#{i}", nil, fn _ ->
          Process.sleep(2)
          i
        end)
      end)
    end)
    |> Enum.each(&Task.await(&1, 30_000))

    m = HubSettings.all()
    assert for(i <- 1..40, do: m["k#{i}"]) == Enum.to_list(1..40)
  end

  test "an unreadable store refuses the update and quarantines nothing", %{dir: dir} do
    p = Path.join(dir, "web_settings.json")
    File.mkdir_p!(p)

    assert_raise RuntimeError, ~r/not readable/, fn -> HubSettings.put("a", 1) end
    assert File.dir?(p)
    assert Path.wildcard(p <> ".corrupt-*") == []
  end

  test "concurrent updates of one counter are serialized" do
    1..30
    |> Enum.map(fn _ -> Task.async(fn -> HubSettings.update("n", 0, &(&1 + 1)) end) end)
    |> Enum.each(&Task.await(&1, 30_000))

    assert HubSettings.get("n") == 30
  end

  test "puts live in the Persist row and never write web_settings.json" do
    HubSettings.put("a", 1)
    refute File.exists?(HubSettings.path())
    assert Polianka.Persist.get(:hub_settings, HubSettings.path()) == %{"a" => 1}
  end

  test "an old web_settings.json is moved into the row on first use", %{dir: dir} do
    File.write!(HubSettings.path(), ~s({"old":7}))
    assert HubSettings.get("old") == 7
    HubSettings.put("new", 8)
    assert HubSettings.all() == %{"old" => 7, "new" => 8}
    refute File.exists?(HubSettings.path())
    assert [_] = Path.wildcard(Path.join(dir, "web_settings.json.migrated-*"))
  end

  test "a corrupt old file is kept aside and the last good settings are used", %{dir: dir} do
    File.write!(HubSettings.path() <> ".last-good", ~s({"a":1,"b":2}))
    File.write!(HubSettings.path(), "{not json")
    assert HubSettings.get("a") == 1

    log = capture_log(fn -> HubSettings.put("c", 3) end)
    assert log =~ "unusable"
    assert HubSettings.all() == %{"a" => 1, "b" => 2, "c" => 3}
    assert [aside] = Path.wildcard(Path.join(dir, "web_settings.json.corrupt-*"))
    assert File.read!(aside) == "{not json"
  end

  test "a recovery whose store write fails is logged and retried on the next change, not a MatchError", %{dir: dir} do
    File.write!(HubSettings.path() <> ".last-good", ~s({"a":1,"b":2}))
    File.write!(HubSettings.path(), "{not json")
    # a store that refuses the write whether or not the table was created before: a view of the table's name
    {:ok, broken} = Exqlite.Sqlite3.open(":memory:")
    :ok = Exqlite.Sqlite3.execute(broken, "CREATE VIEW k_hub_settings AS SELECT 1 AS key, 1 AS body, 1 AS v")
    %{db: good, tables: tables} = :sys.get_state(Polianka.Persist.Db)
    :sys.replace_state(Polianka.Persist.Db, &%{&1 | db: broken})

    try do
      log = capture_log(fn -> assert_raise RuntimeError, ~r/not written/, fn -> HubSettings.put("c", 3) end end)
      assert log =~ "will retry on the next change"
      # still the last good settings, and the unusable file was not moved away before the row exists
      assert HubSettings.all() == %{"a" => 1, "b" => 2}
      assert Path.wildcard(Path.join(dir, "web_settings.json.corrupt-*")) == []
    after
      # the table cache goes back too: the broken store marked the kind created
      :sys.replace_state(Polianka.Persist.Db, &%{&1 | db: good, tables: tables})
    end

    capture_log(fn -> HubSettings.put("c", 3) end)
    assert HubSettings.all() == %{"a" => 1, "b" => 2, "c" => 3}
    assert [_] = Path.wildcard(Path.join(dir, "web_settings.json.corrupt-*"))
  end

  test "a corrupt old file with no last good copy is never overwritten", %{dir: dir} do
    File.write!(HubSettings.path(), "[1,2]")

    capture_log(fn -> assert_raise RuntimeError, ~r/no last good/, fn -> HubSettings.put("c", 3) end end)
    assert File.read!(HubSettings.path()) == "[1,2]"
    assert [_] = Path.wildcard(Path.join(dir, "web_settings.json.corrupt-*"))
  end
end
