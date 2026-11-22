defmodule Polianka.Adopt.DaemonPidTest do
  use ExUnit.Case, async: true
  alias Polianka.Adopt.TsTopic

  setup do
    home = Path.join(System.tmp_dir!(), "pe-dpid-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(home, "active_pids"))
    on_exit(fn -> File.rm_rf(home) end)
    %{home: home}
  end

  defp fake_daemon(home) do
    port = Port.open({:spawn_executable, "/bin/bash"},
      [:binary, args: ["-c", "exec -a jcode-fake-daemon sleep 30"], env: [{~c"JCODE_HOME", String.to_charlist(home)}]])
    {:os_pid, p} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", "#{p}"]) end)
    Process.sleep(100)
    p
  end

  test "a namespaced pid naming another process is not taken as the daemon", %{home: home} do
    File.write!(Path.join([home, "active_pids", "j1"]), "1")
    assert TsTopic.daemon_pid(home, "j1") == nil
  end

  test "the real daemon is found by its JCODE_HOME when the recorded pid is foreign", %{home: home} do
    p = fake_daemon(home)
    File.write!(Path.join([home, "active_pids", "j1"]), "1")
    assert TsTopic.daemon_pid(home, "j1") == p
    File.write!(Path.join([home, "active_pids", "j1"]), "#{p}")
    assert TsTopic.daemon_pid(home, "j1") == p
  end
end
