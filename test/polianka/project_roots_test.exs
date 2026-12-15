defmodule Polianka.ProjectRootsTest do
  use ExUnit.Case, async: true
  alias Polianka.ProjectRoots, as: PR

  @r "/groups/x/projects/pi"
  @live "/data/u/live/polianka-data"

  test "validate: absolute, deep enough, no wildcards or .., never live state" do
    assert PR.validate(@r <> "/jcode/") == {:ok, @r <> "/jcode"}
    assert {:error, _} = PR.validate("rel/path")
    assert {:error, _} = PR.validate("/a/b")
    assert {:error, _} = PR.validate(@r <> "/../x/y/z")
    assert {:error, _} = PR.validate(@r <> "/*")
    Polianka.Config.put_test(:live_data_dir, @live)
    assert {:error, _} = PR.validate(@live <> "/x")
    assert {:error, _} = PR.validate("/data/u/live")
    assert {:error, _} = PR.validate(nil)
  end

  test "add/remove/paths: only Lili's entries count" do
    {:ok, l} = PR.add([], @r <> "/a", "t1")
    {:ok, l} = PR.add(l, @r <> "/a", "t2")
    assert [%{"path" => _, "by" => "human", "at" => "t2"}] = l
    {:ok, l} = PR.add(l, @r <> "/b", "t3")
    assert PR.paths(%{"project_roots" => l}) == [@r <> "/a", @r <> "/b"]
    assert PR.paths(%{"project_roots" => [%{"path" => @r <> "/c", "by" => "agent"}]}) == []
    assert PR.paths(%{"project_roots" => PR.remove(l, @r <> "/a")}) == [@r <> "/b"]
    assert PR.paths(nil) == []
    assert {:error, _} = PR.add(l, "nope", "t")
  end

  test "routine_add: writes inside roots only; data, network, jobs stay Lili's" do
    roots = [@r <> "/jcode"]
    base = @r <> "/jcode"
    assert {:ok, _} = PR.routine_add(%{"write" => ["src/**", @r <> "/jcode/x/*"], "commit" => true}, roots, base)
    assert {:error, _} = PR.routine_add(%{"write" => ["src/**"]}, [], base)
    assert {:error, m} = PR.routine_add(%{"write" => ["/etc/**"]}, roots, base)
    assert m =~ "outside"
    assert {:error, _} = PR.routine_add(%{"write" => ["../other/**"]}, roots, base)
    assert {:error, _} = PR.routine_add(%{"data_write" => ["d"]}, roots, base)
    assert {:error, _} = PR.routine_add(%{"network" => "on"}, roots, base)
    assert {:error, _} = PR.routine_add(%{"jobs" => true}, roots, base)
    assert {:ok, _} = PR.routine_access(%{"write" => ["src/**"], "network" => "off", "read" => ["/"]}, roots, base)
    assert {:error, _} = PR.routine_access(%{"write" => ["src/**"], "network" => "on"}, roots, base)
  end

  test "inside?/blocked?: live state is never inside a root" do
    assert PR.inside?(@r <> "/jcode/a", [@r <> "/jcode"])
    refute PR.inside?(@r <> "/jcodex", [@r <> "/jcode"])
    refute PR.inside?(@r <> "/jcode/core.db", [@r <> "/jcode"])
    Polianka.Config.put_test(:live_data_dir, @live)
    assert PR.blocked?(@live <> "/core.db")
    assert PR.blocked?(nil)
  end

  test "suggestion: the configured roots of the topic's name" do
    Polianka.Config.put_test(:project_root_suggestions, %{"jcode" => [@r <> "/jcode", @r <> "/polianka"]})
    assert PR.suggestion("jcode") == [@r <> "/jcode", @r <> "/polianka"]
    assert PR.suggestion("other") == []
    # the topic's own folder is proposed for every topic
    assert PR.suggestion("other", "/groups/x/home/y/projects/foo") == ["/groups/x/home/y/projects/foo"]
    assert PR.suggestion("other", "/") == []
  end

  @tag :tmp_dir
  test "record/for_topic: the edge projection per topic", %{tmp_dir: d} do
    f = Path.join(d, "pr.json")
    assert PR.for_topic("t", f) == []
    PR.record("t", [%{"path" => @r <> "/a", "by" => "human"}], f)
    PR.record("u", [], f)
    assert PR.for_topic("t", f) == [@r <> "/a"]
    assert PR.for_topic("u", f) == []
  end

  test "broad absolute writes (/**, /*, /, ~) are never routine, even with a base folder" do
    base = @r <> "/jcode/task"
    roots = [@r <> "/jcode"]

    for g <- ["/**", "/*", "/", "~/x/**", "~/**"] do
      assert {:error, _} = PR.routine_add(%{"write" => [g]}, roots, base), "#{g} must not be routine"
    end

    assert {:error, _} = PR.routine_add(%{"write" => ["/**"]}, [], base)
    assert PR.glob_dir("/**", base) == "/"
    assert PR.glob_dir("**", base) == base
    assert {:ok, _} = PR.routine_add(%{"write" => ["**"]}, roots, base)
  end
end
