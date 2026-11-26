defmodule Polianka.Edge.SettingsCacheSeedTest do
  use ExUnit.Case, async: false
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
end
