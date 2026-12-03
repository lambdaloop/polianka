defmodule Polianka.Edge.Runtime.LaunchManagerEffortTest do
  # A manager (topic root) keeps the effort its row stores when its jcode daemon starts from the home config:
  # the config is never rewritten from the row, so jcode would start its provider at the config's (often low)
  # effort until the stored one is applied on restore
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime.Launch

  @tag :tmp_dir
  test "a manager's home config takes its stored effort on launch", %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    File.mkdir_p!(home)
    cfg = Path.join(home, "config.toml")
    File.write!(cfg, "[provider]\nanthropic_reasoning_effort = \"low\"\n")

    s = %{
      "id" => "m1",
      "topic" => "t1",
      "role" => "manager",
      "model" => "claude-haiku-5-5",
      "thinking" => "xhigh",
      "run" => Path.join(tmp, "run")
    }

    st = %{o: [home: home], root: tmp}
    opts = Launch.session_opts(st, s)

    assert opts[:home] == home
    assert File.read!(cfg) =~ "anthropic_reasoning_effort = \"xhigh\""
    refute File.read!(cfg) =~ "\"low\""
  end

  @tag :tmp_dir
  test "a manager row with no stored effort leaves its home config as it is", %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    File.mkdir_p!(home)
    cfg = Path.join(home, "config.toml")
    File.write!(cfg, "[provider]\nanthropic_reasoning_effort = \"low\"\n")

    s = %{
      "id" => "m2",
      "topic" => "t1",
      "role" => "root",
      "model" => "claude-haiku-5-5",
      "run" => Path.join(tmp, "run")
    }

    _ = Launch.session_opts(%{o: [home: home], root: tmp}, s)

    assert File.read!(cfg) == "[provider]\nanthropic_reasoning_effort = \"low\"\n"
  end
end
