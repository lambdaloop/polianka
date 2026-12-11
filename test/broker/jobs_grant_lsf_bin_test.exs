defmodule Polianka.Broker.JobsGrantLsfBinTest do
  @moduledoc """
  A standing login2 jobs grant names the LSF programs bare. A command that runs them by their cluster path
  (/misc/lsf/<version>/<arch>/bin/bjobs) asked a card every time, because the path was not a system dir.
  The cluster LSF bin dirs count like system dirs: the program's name is the grant's program.
  """
  use ExUnit.Case, async: true
  alias Polianka.Broker

  @lsf "/misc/lsf/10.1/linux2.6-glibc2.3-x86_64/bin"
  @grant [%{class: "jobs", pattern: "login2: bsub bjobs bkill bpeek bhosts bqueues bacct bmod"}]

  defp req(argv), do: %{"class" => "jobs", "argv" => argv, "cwd" => "/tmp"}

  test "a granted LSF command named by its cluster bin path is covered" do
    assert Broker.granted?(@grant, req(["ssh", "login2", "#{@lsf}/bjobs", "-u", "all"]))
    assert Broker.granted?(@grant, req(["ssh", "login2", "#{@lsf}/bmod", "123", "-J", "x"]))
  end

  test "the same name under an agent-writable or escaping path is not covered" do
    refute Broker.granted?(@grant, req(["ssh", "login2", "/home/agent/bin/bjobs", "-u", "all"]))
    refute Broker.granted?(@grant, req(["ssh", "login2", "/misc/lsf/10.1/../../home/agent/bjobs", "-u", "all"]))
    refute Broker.granted?(@grant, req(["ssh", "login2", "/misc/lsf/10.1/linux/bin/../../../agent/bjobs"]))
  end

  test "an LSF bin path still grants only the programs the grant names (the scheduler family is one capability)" do
    narrow = [%{class: "jobs", pattern: "login2: bjobs"}]
    refute Broker.granted?(narrow, req(["ssh", "login2", "#{@lsf}/rm", "-rf", "x"]))
    assert Broker.granted?(narrow, req(["ssh", "login2", "#{@lsf}/bjobs", "-u", "all"]))
    assert Broker.granted?(narrow, req(["ssh", "login2", "#{@lsf}/bkill", "1"]))
  end
end
