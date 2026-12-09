defmodule Polianka.Scripts.RestartFollowTest do
  # scripts/restart.sh runs the topic nodes' hot load on the release the hub now runs (follow_nodes), in the foreground, after a
  # healthy restart and after a healthy rollback. The function is cut out of the script and run against a stub
  # node-hot-load.sh, so no unit, hub or node is touched.
  use ExUnit.Case, async: true

  @restart Path.expand("scripts/restart.sh")

  setup do
    base = Path.join(System.tmp_dir!(), "pe-rf-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "scripts"))
    File.mkdir_p!(Path.join(base, "var/releases/cur"))
    File.ln_s!(Path.join(base, "var/releases/cur"), Path.join(base, "var/releases/current"))
    stub = Path.join(base, "scripts/node-hot-load.sh")

    File.write!(stub, ~S"""
    #!/usr/bin/env bash
    printf '%s|%s\n' "${POLIANKA_TOPICS_DIR:-}" "$*" > "$FAKE_OUT"
    """)

    File.chmod!(stub, 0o755)
    on_exit(fn -> File.rm_rf(base) end)
    {:ok, base: base, out: Path.join(base, "called")}
  end

  defp follow_nodes_fn do
    [fn_text] = Regex.run(~r/^follow_nodes\(\) \{\n.*?^\}\n/ms, File.read!(@restart))
    fn_text
  end

  defp wait_file(path, n \\ 50) do
    cond do
      File.exists?(path) and File.read!(path) != "" -> File.read!(path)
      n == 0 -> flunk("the detached node hot load did not run: #{path}")
      true -> Process.sleep(100) && wait_file(path, n - 1)
    end
  end

  test "follow_nodes runs the node hot load in the foreground on the current release, with the topics dir", ctx do
    topics = Path.join(ctx.base, "topics")
    {real, 0} = System.cmd("readlink", ["-f", Path.join(ctx.base, "var/releases/current")], env: [])
    script = "set -euo pipefail\nROOT=#{ctx.base}\nunit=polianka-elixir\n" <> follow_nodes_fn() <> "follow_nodes\n"

    assert {_, 0} =
             System.cmd("bash", ["-c", script],
               env: [{"POLIANKA_TOPICS_DIR", topics}, {"FAKE_OUT", ctx.out}],
               stderr_to_stdout: true
             )

    assert File.read!(ctx.out) == "#{topics}|#{String.trim(real)}\n"
    assert File.read!(Path.join(ctx.base, "var/hot-reload.log")) =~ "node follow after the restart"
  end

  test "follow_nodes does not stop a restart when the current release link is missing", ctx do
    File.rm!(Path.join(ctx.base, "var/releases/current"))

    script =
      "set -euo pipefail\nROOT=#{ctx.base}\nunit=polianka-elixir\n" <> follow_nodes_fn() <> "follow_nodes\necho after\n"

    assert {out, 0} =
             System.cmd("bash", ["-c", script],
               env: [{"POLIANKA_TOPICS_DIR", Path.join(ctx.base, "topics")}, {"FAKE_OUT", ctx.out}],
               stderr_to_stdout: true
             )

    assert out =~ "node follow skipped"
    assert out =~ "after"
    refute File.exists?(ctx.out)
    assert File.read!(Path.join(ctx.base, "var/hot-reload.log")) =~ "node follow skipped after the restart"
  end

  test "follow_nodes skips when the unit cannot be read and names no topics dir", ctx do
    bin = Path.join(ctx.base, "bin")
    File.mkdir_p!(bin)
    systemctl = Path.join(bin, "systemctl")
    File.write!(systemctl, "#!/usr/bin/env bash\nexit 1\n")
    File.chmod!(systemctl, 0o755)

    script =
      "set -euo pipefail\nROOT=#{ctx.base}\nunit=polianka-elixir\n" <> follow_nodes_fn() <> "follow_nodes\necho after\n"

    assert {out, 0} =
             System.cmd("bash", ["-c", script],
               env: [
                 {"POLIANKA_TOPICS_DIR", ""},
                 {"FAKE_OUT", ctx.out},
                 {"PATH", bin <> ":" <> System.get_env("PATH", "")}
               ],
               stderr_to_stdout: true
             )

    assert out =~ "node follow skipped"
    assert out =~ "after"
    refute File.exists?(ctx.out)
  end

  test "follow_nodes runs the default topics dir when the readable unit names none", ctx do
    bin = Path.join(ctx.base, "bin")
    File.mkdir_p!(bin)
    systemctl = Path.join(bin, "systemctl")
    File.write!(systemctl, "#!/usr/bin/env bash\necho 'POLIANKA_ROLE=core POLIANKA_DATA=/nvme1/x'\n")
    File.chmod!(systemctl, 0o755)
    {real, 0} = System.cmd("readlink", ["-f", Path.join(ctx.base, "var/releases/current")], env: [])

    script =
      "set -euo pipefail\nROOT=#{ctx.base}\nunit=polianka-elixir\n" <> follow_nodes_fn() <> "follow_nodes\necho after\n"

    assert {out, 0} =
             System.cmd("bash", ["-c", script],
               env: [
                 {"POLIANKA_TOPICS_DIR", ""},
                 {"FAKE_OUT", ctx.out},
                 {"PATH", bin <> ":" <> System.get_env("PATH", "")}
               ],
               stderr_to_stdout: true
             )

    refute out =~ "node follow skipped"
    assert wait_file(ctx.out) == "|#{String.trim(real)}\n"
  end

  test "restart.sh calls follow_nodes on a healthy restart and after a healthy rollback" do
    text = File.read!(@restart)
    assert text =~ "if health; then follow_nodes; exit 0; fi"
    assert text =~ "    follow_nodes\n    PE_NOTE=\"rolled back to $prev\""
  end
end
