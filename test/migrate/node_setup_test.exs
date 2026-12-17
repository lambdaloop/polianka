defmodule Polianka.Migrate.NodeSetupTest do
  use ExUnit.Case, async: true

  alias Polianka.Migrate.NodeSetup

  @moduletag :tmp_dir

  defp opts(dir, extra \\ []) do
    Keyword.merge(
      [
        topics_dir: Path.join(dir, "topics"),
        host: "m1.example",
        url: "ws://127.0.0.1:8442/ws/topic",
        runtime: [edge: "m1", home: "/jhome", worktrees_dir: "/wt", repo: nil],
        jcode_bin: "/bin/jcode",
        hub_data: "/d/hub",
        token_ok_fun: fn _, _ -> :error end,
        mint_fun: fn host, host -> "tok-new" end,
        enable_fun: fn -> :ok end
      ],
      extra
    )
  end

  test "a dry run says what it would do and changes nothing", %{tmp_dir: dir} do
    {lines, 0} =
      NodeSetup.run(
        opts(dir, dry_run: true, mint_fun: fn _, _ -> flunk("minted") end, enable_fun: fn -> flunk("enabled") end)
      )

    text = Enum.join(lines, "\n")
    assert text =~ "dry run"
    assert text =~ "mint a host token for m1.example"
    assert text =~ "POLIANKA_JCODE_HOME=/jhome"
    refute text =~ "tok-"
    refute File.exists?(Path.join(dir, "topics"))
  end

  test "it writes node.env with mode 0600 and the minted token", %{tmp_dir: dir} do
    assert {[line], 0} = NodeSetup.run(opts(dir))
    assert line =~ "minted"
    env = NodeSetup.read(Path.join(dir, "topics"))

    assert %{
             "POLIANKA_HUB_URL" => "ws://127.0.0.1:8442/ws/topic",
             "POLIANKA_HUB_TOKEN" => "tok-new",
             "POLIANKA_NODE_HOST" => "m1.example",
             "POLIANKA_EDGE" => "m1",
             "POLIANKA_JCODE_HOME" => "/jhome",
             "POLIANKA_JCODE_BIN" => "/bin/jcode",
             "POLIANKA_WORKTREES" => "/wt",
             "POLIANKA_HUB_DATA" => "/d/hub"
           } = env

    refute Map.has_key?(env, "POLIANKA_REPO")
    import Bitwise
    assert (File.stat!(NodeSetup.path(Path.join(dir, "topics"))).mode &&& 0o777) == 0o600
    assert (File.stat!(Path.join(dir, "topics")).mode &&& 0o777) == 0o700
  end

  test "a second run keeps a token that is still valid and mints when it is not", %{tmp_dir: dir} do
    {_, 0} = NodeSetup.run(opts(dir))

    valid = [
      token_ok_fun: fn "tok-new", "m1.example" -> {:ok, "m1.example"} end,
      mint_fun: fn _, _ -> flunk("minted") end
    ]

    assert {[line], 0} = NodeSetup.run(opts(dir, valid))
    assert line =~ "kept"
    assert NodeSetup.read(Path.join(dir, "topics"))["POLIANKA_HUB_TOKEN"] == "tok-new"

    assert {[line], 0} = NodeSetup.run(opts(dir, mint_fun: fn _, _ -> "tok-2" end))
    assert line =~ "minted"
    assert NodeSetup.read(Path.join(dir, "topics"))["POLIANKA_HUB_TOKEN"] == "tok-2"
  end

  test "a runtime without a jcode home is an error and writes nothing", %{tmp_dir: dir} do
    assert {[text], 1} = NodeSetup.run(opts(dir, runtime: [edge: "m1"]))
    assert text =~ "POLIANKA_JCODE_HOME"
    refute File.exists?(NodeSetup.path(Path.join(dir, "topics")))
  end

  test "a hub that cannot be enabled stops before anything is written", %{tmp_dir: dir} do
    assert {[text], 1} = NodeSetup.run(opts(dir, enable_fun: fn -> {:error, :boom} end))
    assert text =~ "boom"
    refute File.exists?(NodeSetup.path(Path.join(dir, "topics")))
  end

  test "a setting with a line break is refused", %{tmp_dir: dir} do
    assert {[text], 1} = NodeSetup.run(opts(dir, runtime: [edge: "m1", home: "/a\nb", worktrees_dir: "/wt"]))
    assert text =~ "line break"
  end

  test "the hub names its data dir in an existing node.env and leaves the rest", %{tmp_dir: dir} do
    topics = Path.join(dir, "topics")
    assert NodeSetup.record_hub_data(topics, "/d/hub") == :ok
    refute File.exists?(NodeSetup.path(topics))

    {_, 0} = NodeSetup.run(opts(dir, hub_data: "/d/old"))
    before = NodeSetup.read(topics)
    assert NodeSetup.record_hub_data(topics, "/d/hub") == :ok
    assert NodeSetup.read(topics) == Map.put(before, "POLIANKA_HUB_DATA", "/d/hub")
    import Bitwise
    assert (File.stat!(NodeSetup.path(topics)).mode &&& 0o777) == 0o600
    assert NodeSetup.record_hub_data(topics, "/d/a\nb") == {:error, :line_break}
  end

  test "the hub records the human's name in node.env and drops it when unset", %{tmp_dir: dir} do
    topics = Path.join(dir, "topics")
    Polianka.Config.put_test(:user_display_name, "Ann")
    {_, 0} = NodeSetup.run(opts(dir, hub_data: "/d/hub"))
    assert NodeSetup.read(topics)["POLIANKA_USER_DISPLAY_NAME"] == "Ann"

    assert NodeSetup.record_hub_env(topics, %{"POLIANKA_USER_DISPLAY_NAME" => "Bo"}) == :ok
    assert NodeSetup.read(topics)["POLIANKA_USER_DISPLAY_NAME"] == "Bo"
    assert NodeSetup.record_hub_env(topics, %{"POLIANKA_USER_DISPLAY_NAME" => nil}) == :ok
    refute Map.has_key?(NodeSetup.read(topics), "POLIANKA_USER_DISPLAY_NAME")
    assert NodeSetup.read(topics)["POLIANKA_HUB_DATA"] == "/d/hub"
  end
end
