defmodule Polianka.Broker.JobsGrantMatchTest do
  @moduledoc """
  A jobs grant for login1.int.janelia.org covered no request from login1: the agent types the short
  name, and a `cd` before the command made the line a shell chain. Both are the same grant. Shapes that
  chain again, pipe, set variables or run a script or wrapper stay outside it.
  """
  use ExUnit.Case, async: true
  alias Polianka.Broker

  @lsf "/misc/lsf/10.1/linux3.10-glibc2.17-x86_64/bin"
  @dir "/groups/karashchuk/home/karashchukl/projects/posetail/bootstrap"
  @grant [%{class: "jobs", pattern: "login1.int.janelia.org: bsub bjobs bkill bpeek bhosts bqueues bacct bmod"}]

  defp req(argv), do: %{"class" => "jobs", "argv" => argv, "cwd" => "/tmp"}
  defp ssh(host, cmd), do: ["ssh", "-o", "BatchMode=yes", host, cmd]

  test "a grant for the full host name covers the short name the agent types" do
    assert Broker.granted?(@grant, req(ssh("login1", "#{@lsf}/bsub -J x -o /g/x.out jobs/x.sh")))
    assert Broker.granted?(@grant, req(["ssh", "login1", "#{@lsf}/bjobs", "-u", "all"]))
    assert Broker.granted?(@grant, req(["ssh", "login1.int.janelia.org", "bjobs", "-u", "all"]))
  end

  test "a short name is not another machine: other hosts and other domains stay refused" do
    refute Broker.granted?(@grant, req(ssh("login2", "bsub -J x")))
    refute Broker.granted?(@grant, req(ssh("login1.evil.example", "bsub -J x")))
    refute Broker.granted?(@grant, req(ssh("login", "bsub -J x")))
  end

  test "a leading cd to a plain directory is covered like the command after it" do
    assert Broker.granted?(
             @grant,
             req(ssh("login1", "cd #{@dir} && #{@lsf}/bsub -J render -q local -n 2 jobs/render.sh"))
           )

    assert Broker.granted?(@grant, req(["ssh", "login1", "cd", @dir, "&&", "#{@lsf}/bsub", "-J", "render"]))
  end

  test "a cd that chains again, takes a variable or quote, or runs another program stays refused" do
    refute Broker.granted?(@grant, req(ssh("login1", "cd #{@dir} && cd /tmp && bsub -J x")))
    refute Broker.granted?(@grant, req(ssh("login1", "cd $HOME/x && bsub -J x")))
    refute Broker.granted?(@grant, req(ssh("login1", "cd '#{@dir}' && bsub -J x")))
    refute Broker.granted?(@grant, req(ssh("login1", "cd #{@dir} && bsub -J x; rm -rf /")))
    refute Broker.granted?(@grant, req(ssh("login1", "cd #{@dir} && bash jobs/x.sh")))
    refute Broker.granted?(@grant, req(ssh("login1", "cd #{@dir} && rm -rf results")))
  end

  test "shell shapes that run more than the granted program stay refused" do
    refute Broker.granted?(@grant, req(ssh("login1", "#{@lsf}/bjobs -w | sort | uniq -c")))
    refute Broker.granted?(@grant, req(ssh("login1", "NAMES=x #{@lsf}/bsub -J x")))
    refute Broker.granted?(@grant, req(ssh("login1", "bash -c 'cd #{@dir} && bsub -J x'")))
  end

  test "a narrow grant still covers only its programs after the cd" do
    narrow = [%{class: "jobs", pattern: "login1.int.janelia.org: bjobs"}]
    refute Broker.granted?(narrow, req(ssh("login1", "cd #{@dir} && rm -rf results")))
    assert Broker.granted?(narrow, req(ssh("login1", "cd #{@dir} && #{@lsf}/bjobs -u all")))
  end
end
