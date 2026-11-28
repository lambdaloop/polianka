defmodule Polianka.SettingsTest do
  use ExUnit.Case, async: true
  alias Polianka.Settings

  test "four presets match the old session types" do
    assert Settings.preset("build") == %{"access" => ["code"], "pace" => "solo", "plan" => "first"}
    assert Settings.preset("research") == %{"access" => ["read"], "pace" => "solo", "plan" => "off"}
    assert Settings.preset("ops") == %{"access" => ["jobs", "data"], "pace" => "tending", "plan" => "off"}
    assert Settings.preset("studio") == %{"access" => ["code"], "pace" => "together", "plan" => "off"}
    assert Settings.preset("nope") == nil
    assert Settings.preset_of(Settings.preset("ops")) == "ops"
    assert Settings.preset_of(%{"access" => ["code", "jobs"], "pace" => "solo", "plan" => "off"}) == nil
  end

  test "check validates each setting" do
    assert Settings.check("pace", "together") == {:ok, "together"}
    assert {:error, _} = Settings.check("pace", "fast")
    assert Settings.check("plan", "first") == {:ok, "first"}
    assert {:error, _} = Settings.check("plan", "maybe")
    assert Settings.check("access", ["jobs", "code"]) == {:ok, ["code", "jobs"]}
    assert Settings.check("access", "code, data") == {:ok, ["code", "data"]}
    assert {:error, "unknown access root"} = Settings.check("access", ["root"])
    assert {:error, _} = Settings.check("colour", "red")
  end

  test "access_list: read is the floor and any other tag replaces it" do
    assert Settings.access_list([]) == ["read"]
    assert Settings.access_list(["read", "code"]) == ["code"]
    assert Settings.access_list(["data", "jobs", "code", "code"]) == ["code", "jobs", "data"]
  end

  describe "of_row: sessions started before settings existed" do
    test "map by type through the preset" do
      for mode <- ~w(build research ops studio) do
        assert Settings.of_row(%{"mode" => mode}) == Settings.preset(mode)
      end
    end

    test "granted access shows on top of the preset" do
      row = %{"mode" => "research", "access" => %{"commit" => true, "jobs" => true}}
      assert Settings.of_row(row)["access"] == ["code", "jobs"]
      assert Settings.of_row(row)["pace"] == "solo"
    end

    test "unknown or missing mode falls back to research" do
      assert Settings.of_row(%{}) == Settings.preset("research")
      assert Settings.of_row(%{"mode" => "weird"}) == Settings.preset("research")
    end
  end

  describe "of_row: stored settings" do
    test "pace and plan are the stored values, code and jobs follow the declared access" do
      row = %{
        "mode" => "research",
        "settings" => %{"access" => ["code"], "pace" => "together", "plan" => "first"},
        "access" => %{"commit" => true}
      }

      assert Settings.of_row(row) == %{"access" => ["code"], "pace" => "together", "plan" => "first"}
      narrowed = put_in(row, ["access", "commit"], false)
      assert Settings.of_row(narrowed)["access"] == ["read"]
    end

    test "a JSON string works too" do
      row = %{"mode" => "build", "settings" => ~s({"access":["jobs"],"pace":"tending","plan":"off"})}
      assert Settings.of_row(row) == %{"access" => ["jobs"], "pace" => "tending", "plan" => "off"}
    end
  end

  describe "apply_access" do
    test "code sets commit, removing it drops write paths" do
      acc = Settings.apply_access(%{"write" => ["/x"], "network" => true}, ["code"])
      assert acc["commit"] == true
      assert acc["write"] == ["/x"]
      acc = Settings.apply_access(acc, ["read"])
      assert acc["commit"] == false
      assert acc["write"] == []
      assert acc["network"] == true
    end

    test "jobs toggles jobs and host list" do
      acc = Settings.apply_access(%{"job_hosts" => ["h"]}, ["jobs"])
      assert acc["jobs"] == true
      acc = Settings.apply_access(acc, ["code"])
      assert acc["jobs"] == false and acc["job_hosts"] == []
    end

    test "data paths are stashed on removal and restored when switched on again" do
      declared = %{"data_write" => ["/d"]}
      stash = Settings.data_stash(declared, ["read"])
      assert stash == %{"data_write" => ["/d"]}
      off = Settings.apply_access(declared, ["read"], stash)
      assert off["data_write"] == []
      on = Settings.apply_access(off, ["data"], stash)
      assert on["data_write"] == ["/d"]
      assert Settings.data_stash(declared, ["data"]) == %{}
    end
  end

  test "block ids name one prompt block per value" do
    assert Settings.block_ids(%{"access" => ["code", "jobs"], "pace" => "solo", "plan" => "first"}) ==
             ["settings/access/code", "settings/access/jobs", "settings/pace/solo", "settings/plan/first"]

    assert Settings.block_id("pace", "tending") == "settings/pace/tending"
  end

  test "every block of every value ships as a prompt file" do
    root = Path.join([File.cwd!(), "priv", "prompts"])

    for s <- Settings.setting_names(), v <- Settings.values(s) do
      path = Path.join(root, Settings.block_id(s, v) <> ".md")
      assert File.exists?(path), "missing #{path}"
      assert File.read!(path) =~ "id: #{Settings.block_id(s, v)}"
    end
  end
end
