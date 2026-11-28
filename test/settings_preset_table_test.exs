defmodule Polianka.SettingsPresetTableTest do
  @moduledoc "The four preset shortcuts behave exactly as the old session types did (grants, role family, format), with the types derived from the three settings."
  use ExUnit.Case, async: true
  alias Polianka.{Access, Settings}
  alias PoliankaWeb.StudioLive

  @table [
    # preset, commit, jobs, network, family, format
    {"build", true, false, "on", "build", "gated"},
    {"research", false, false, "on", "research", "async"},
    {"ops", false, true, "on", "ops", "async"},
    {"studio", true, false, "hub-only", "studio", "live"}
  ]

  for {preset, commit, jobs, net, family, format} <- @table do
    test "preset #{preset} keeps its grants, role family and format" do
      s = Settings.preset(unquote(preset))
      acc = Access.template(s, nil)
      assert acc["commit"] == unquote(commit)
      assert acc["jobs"] == unquote(jobs)
      assert acc["network"] == unquote(net)
      # the settings map and the legacy name give the same template
      assert Access.template(unquote(preset), nil) == acc
      assert Settings.family(s) == unquote(family)
      assert Settings.format(s) == unquote(format)
      assert Settings.mode_of(s) == unquote(preset)
    end

    test "preset #{preset} composes one prompt block per setting value, all present" do
      for id <- Settings.block_ids(Settings.preset(unquote(preset))) do
        assert File.exists?(Path.join([Application.app_dir(:polianka, "priv"), "prompts", id <> ".md"])), id
      end
    end
  end

  test "a custom mix has no preset name and takes the family of its strongest setting" do
    s = %{"access" => ["code", "jobs"], "pace" => "tending", "plan" => "off"}
    assert Settings.preset_of(s) == nil
    assert Settings.family(s) == "build"
    assert Settings.mode_of(s) == "build"
    assert Access.template(s, nil)["jobs"] == true
  end

  test "a legacy row with only the old type maps through the preset table" do
    assert Settings.of_row(%{"mode" => "studio"})["pace"] == "together"
    assert Settings.of_row(%{"mode" => "ops"})["access"] == ["jobs", "data"]
    assert Settings.of_row(%{"mode" => "build"})["plan"] == "first"
    topic = %{sessions: [%{id: "a", mode: "studio"}, %{id: "b", mode: "research"}, %{id: "c", mode: "ops"}]}
    assert for(s <- StudioLive.with_pace(topic, "together"), do: s.id) == ["a"]
    assert for(s <- StudioLive.with_pace(topic, "solo"), do: s.id) == ["b"]
    assert for(s <- StudioLive.with_pace(topic, "tending"), do: s.id) == ["c"]
  end

  test "preset labels say the three settings, not the old type words" do
    for p <- Settings.preset_names() do
      label = Settings.preset_label(p)
      refute label =~ ~r/\b(build|research|ops|studio)\b/i
      assert label =~ "solo" or label =~ "together" or label =~ "tending"
    end
  end
end
