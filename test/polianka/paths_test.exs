defmodule Polianka.PathsTest do
  use ExUnit.Case, async: true
  alias Polianka.Paths

  @script Path.expand("../../bin/polianka-paths.sh", __DIR__)

  # both implementations of the rule, under the same environment
  defp both(env) do
    {out, 0} = System.cmd("bash", [@script], env: Enum.to_list(env))
    {Paths.default_topics_dir(env), String.trim(out)}
  end

  defp env(home, extra) do
    Map.merge(
      %{
        "HOME" => home,
        "USER" => "nobody-polianka-test",
        "XDG_DATA_HOME" => nil,
        "POLIANKA_TOPICS_DIR" => nil,
        "POLIANKA_FAST_DISK" => nil
      },
      extra
    )
  end

  @tag :tmp_dir
  test "no fast disk: XDG data dir under HOME", %{tmp_dir: home} do
    want = Path.join(home, ".local/share/polianka/topics")
    assert both(env(home, %{})) == {want, want}
  end

  @tag :tmp_dir
  test "XDG_DATA_HOME wins over HOME", %{tmp_dir: home} do
    want = Path.join(home, "xdg/polianka/topics")
    assert both(env(home, %{"XDG_DATA_HOME" => Path.join(home, "xdg")})) == {want, want}
  end

  @tag :tmp_dir
  test "an existing fast disk holds polianka-data/topics, even read-only", %{tmp_dir: home} do
    fast = Path.join(home, "fast")
    File.mkdir_p!(fast)
    want = Path.join(fast, "polianka-data/topics")
    assert both(env(home, %{"POLIANKA_FAST_DISK" => fast})) == {want, want}
    File.chmod!(fast, 0o555)
    assert both(env(home, %{"POLIANKA_FAST_DISK" => fast})) == {want, want}
    File.chmod!(fast, 0o755)
  end

  @tag :tmp_dir
  test "a fast disk that does not exist falls back to XDG", %{tmp_dir: home} do
    want = Path.join(home, ".local/share/polianka/topics")
    assert both(env(home, %{"POLIANKA_FAST_DISK" => Path.join(home, "none")})) == {want, want}
  end

  @tag :tmp_dir
  test "POLIANKA_TOPICS_DIR is returned unchanged", %{tmp_dir: home} do
    assert both(env(home, %{"POLIANKA_TOPICS_DIR" => "/x/topics"})) == {"/x/topics", "/x/topics"}
  end
end
