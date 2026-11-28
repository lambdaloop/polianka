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

  test "the grant is still bound to the host and the program" do
    refute granted?(["ssh", "login2", "bsub x"])
    refute granted?(["ssh", "login1", "rm -rf x"])
    refute granted?(["ssh", "login1", "/bin/bash -c bsub"])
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
end
