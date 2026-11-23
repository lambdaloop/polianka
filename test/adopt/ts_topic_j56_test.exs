defmodule Polianka.Adopt.TsTopicJ56Test do
  use ExUnit.Case, async: true
  alias Polianka.Adopt.TsTopic
  @moduletag :tmp_dir

  test "J56: topic slug, hub.json created from the paired hub, kept when present", %{tmp_dir: dir} do
    assert TsTopic.valid_slug?("my-topic1")
    refute TsTopic.valid_slug?("-x")
    refute TsTopic.valid_slug?("Big")
    refute TsTopic.valid_slug?(String.duplicate("a", 41))
    cfg = Path.join(dir, "cfg")
    File.mkdir_p!(cfg)
    File.write!(Path.join(cfg, "config.json"), ~s({"hub_url":"https://hub.example","host_alias":"ws1"}))
    folder = Path.join(dir, "t")
    assert {:error, :no_hub} = TsTopic.ensure_hub_json(folder, %{"POLIANKA_CONFIG_DIR" => Path.join(dir, "none")})
    assert {:created, p} = TsTopic.ensure_hub_json(folder, %{"POLIANKA_CONFIG_DIR" => cfg})
    assert %{"hub_url" => "https://hub.example", "host_alias" => "ws1"} = JSON.decode!(File.read!(p))
    assert :exists = TsTopic.ensure_hub_json(folder, %{"POLIANKA_HUB_URL" => "https://other"})
    assert String.length(Path.basename(TsTopic.root_home(folder, "t", dir))) == 16
  end
end
