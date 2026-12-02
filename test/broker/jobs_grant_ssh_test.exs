defmodule Polianka.Broker.JobsGrantSshTest do
  @moduledoc """
  A standing jobs grant `host: bsub` matched only the first word of the remote command, so
  `ssh host "bsub x; anything"` (or an ssh option that runs a local command) rode on it.
  """
  use ExUnit.Case, async: true
  alias Polianka.Broker

  @grant [%{class: "jobs", pattern: "login1: bsub"}]

  defp req(argv), do: %{"class" => "jobs", "argv" => argv, "cwd" => "/tmp"}
  defp granted?(argv), do: Broker.granted?(@grant, req(argv))

  test "the plain granted command is covered" do
    assert granted?(["ssh", "login1", "bsub -J x python a.py"])
    assert granted?(["ssh", "-o", "BatchMode=yes", "me@login1", "bsub", "-J", "x", "python", "a.py"])
    assert granted?(["ssh", "login1", "bsub -J 'a;b' \"python c.py > out\""])
  end

  test "a plain sh -c around the granted ssh submit is covered; one that chains is not" do
    assert granted?(["sh", "-c", "ssh login1 'bsub -J x python a.py'"])
    refute granted?(["sh", "-c", "ssh login1 'bsub x'; rm -rf ~"])
    refute granted?(["sh", "-c", "ssh login1 bsub x | sh"])
  end

  test "the grant is still bound to the host and the program" do
    refute granted?(["ssh", "login2", "bsub x"])
    refute granted?(["ssh", "login1", "rm -rf x"])
    refute granted?(["ssh", "login1", "/bin/bash -c 'bsub x; rm y'"])
  end

  test "a remote command that chains, pipes, redirects or substitutes is not covered" do
    for cmd <- [
          "bsub x; rm -rf ~",
          "bsub x && rm -rf ~",
          "bsub x | sh",
          "bsub x & rm y",
          "bsub $(rm y)",
          "bsub `rm y`",
          "bsub x > /etc/y",
          "bsub x\nrm y",
          "bsub \"$(rm y)\""
        ] do
      refute granted?(["ssh", "login1", cmd]), inspect(cmd)
    end

    refute granted?(["ssh", "login1", "bsub", "x;", "rm", "y"])
  end

  test "ssh options that run local commands are not covered" do
    for opts <- [
          ["-o", "ProxyCommand=touch /tmp/x"],
          ["-oProxyCommand=touch /tmp/x"],
          ["-o", "LocalCommand=touch /tmp/x", "-o", "PermitLocalCommand=yes"],
          ["-F", "/tmp/evil_config"],
          ["-F/tmp/evil_config"]
        ] do
      refute granted?(["ssh"] ++ opts ++ ["login1", "bsub x"]), inspect(opts)
    end
  end

  test "a program is matched by its name only when it is bare or in a system dir, never by basename of any path" do
    refute granted?(["ssh", "login1", "/agent/dir/bsub x"])
    refute granted?(["ssh", "login1", "./bsub x"])
    refute granted?(["/agent/dir/bsub", "-J", "x"])
    refute Broker.granted?([%{class: "jobs", pattern: "local: bsub"}], req(["/agent/dir/bsub", "x"]))
    assert Broker.granted?([%{class: "jobs", pattern: "local: bsub"}], req(["bsub", "x"]))
    assert Broker.granted?([%{class: "jobs", pattern: "local: bsub"}], req(["/usr/bin/bsub", "x"]))
    assert granted?(["ssh", "login1", "/usr/bin/bsub x"])
    # an agent-written program named ssh is not ssh: it runs locally and matches no grant for a host
    refute granted?(["/agent/dir/ssh", "login1", "bsub x"])
    assert {"local", "/agent/dir/ssh"} == Broker.jobs_target(["/agent/dir/ssh", "login1", "bsub x"])
    assert {"login1", "bsub"} == Broker.jobs_target(["/usr/bin/ssh", "login1", "bsub x"])
  end

  test "options after the host are not skipped, so they cannot hide a command" do
    refute granted?(["ssh", "login1", "-oProxyCommand=touch /tmp/x", "bsub x"])
    refute granted?(["ssh", "login1", "-o", "ProxyCommand=touch /tmp/x", "bsub", "x"])
    refute granted?(["ssh", "login1", "-F", "/tmp/evil", "bsub", "x"])
    assert {"login1", ""} == Broker.jobs_target(["ssh", "login1", "-oProxyCommand=x", "bsub"])
    # a dash after the program belongs to that program
    assert granted?(["ssh", "login1", "bsub", "-J", "x"])
  end

  test "the legacy command-line pattern also refuses an unsafe ssh request" do
    legacy = [%{class: "jobs", pattern: "ssh login1 *"}]
    assert Broker.granted?(legacy, req(["ssh", "login1", "bsub x"]))
    refute Broker.granted?(legacy, req(["ssh", "login1", "bsub x; rm y"]))
    refute Broker.granted?(legacy, req(["ssh", "-oProxyCommand=touch /tmp/x", "login1", "bsub x"]))
  end

  test "ssh value options -W -O -I -Q -e consume their value before the host" do
    assert {"login1", "bsub"} == Broker.jobs_target(["ssh", "-W", "h:22", "login1", "bsub x"])
    assert {"login1", "bsub"} == Broker.jobs_target(["ssh", "-e", "none", "-I", "lib", "login1", "bsub x"])
  end
end
