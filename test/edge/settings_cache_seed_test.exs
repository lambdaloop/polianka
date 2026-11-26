defmodule Polianka.Edge.SettingsCacheSeedTest do
  use ExUnit.Case, async: false
  alias Polianka.Access.Envelope, as: AccessEnvelope
  alias Polianka.Edge.Runtime.SettingsCache

  @topic "seed-topic-test"

  test "a topic with stored roots starts with them in its settings, a topic without starts empty" do
    roots = [%{"path" => "/tmp/seed-root", "by" => "human"}]
    before = Polianka.ProjectRoots.load(Polianka.ProjectRoots.path())
    on_exit(fn -> Polianka.Persist.put(:project_roots, Polianka.ProjectRoots.path(), before) end)

    assert SettingsCache.seed(@topic) == %{}
    Polianka.ProjectRoots.record(@topic, roots)
    assert SettingsCache.seed(@topic) == %{@topic => %{"project_roots" => roots}}
    assert SettingsCache.seed("other-topic-without-roots") == %{}
  end

  test "settings other than project_roots survive a restart, one kv row per topic" do
    db = Polianka.EdgeStore.open(Path.join(System.tmp_dir!(), "seed_#{System.unique_integer([:positive])}.db"))
    on_exit(fn -> Polianka.EdgeStore.close(db) end)

    :ok = AccessEnvelope.cache(db, "ta", %{"ta" => %{"llm_ranking" => true}}, %{})
    :ok = AccessEnvelope.cache(db, "tb", %{"tb" => %{"auto_relaunch" => true}}, %{})

    assert SettingsCache.seed("ta", db) == %{"ta" => %{"llm_ranking" => true}}
    assert SettingsCache.seed("tb", db) == %{"tb" => %{"auto_relaunch" => true}}
    assert SettingsCache.seed("tc", db) == %{}
  end
end
