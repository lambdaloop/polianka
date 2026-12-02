defmodule Polianka.Sandbox.SelfTestNestedGrantTest do
  # a write grant under the topic dev/ read-only overlay is bound again on top of it: the launch
  # self-test must not report it as a bind gap
  use ExUnit.Case, async: false
  alias Polianka.Sandbox
  alias Polianka.Sandbox.SelfTest

  setup do
    base = Path.join(System.tmp_dir!(), "pe-stn-#{System.unique_integer([:positive])}-#{System.pid()}")
    File.mkdir_p!(base)
    base = Polianka.Guard.Paths.os_realpath(base)
    on_exit(fn -> File.rm_rf(base) end)
    uh = Path.join(base, "user")
    data = Path.join(base, "data")
    rt = Path.join(base, "rt")
    repo = Path.join(base, "repo")
    jhome = Path.join(data, "edge/home")
    run = Path.join(data, "edge/run/s1")

    for d <- [uh, rt, repo, jhome, run, Path.join(repo, "dev/sessions/s1"), Path.join(repo, "dev/specs")],
        do: File.mkdir_p!(d)

    {:ok, b: %{uh: uh, data: data, rt: rt, repo: repo, jhome: jhome, run: run}}
  end

  defp inp(b, access) do
    %{
      session: "s1",
      access: access,
      repo: b.repo,
      cwd: b.repo,
      private_tmp: Path.join(b.run, "tmp"),
      home: b.uh,
      user_home: b.uh,
      config_dir: Path.join(b.uh, ".config/polianka"),
      host_rw: [b.jhome, b.run],
      data_dir: b.data,
      runtime_dir: b.rt,
      argv: [Path.join(b.uh, ".jcode/builds/current/jcode"), "api-bridge"]
    }
  end

  test "a session folder that holds its own topic-shaped dev/ tree: the nested own dir is no bind gap", %{b: b} do
    s = Path.join(b.repo, "dev/sessions/s1")
    nested = Path.join(s, "dev/sessions/s1")
    File.mkdir_p!(nested)
    access = %{write: [s, nested], data_write: []}

    for {repo, cwd} <- [{b.repo, s}, {s, s}] do
      i = %{inp(b, access) | repo: repo, cwd: cwd}
      spec = Sandbox.build(i)
      assert SelfTest.bind_gaps(i, spec) == []
    end
  end

  for {name, rel} <- [session_dir: "dev/sessions/s1", specs: "dev/specs"] do
    test "an absolute write grant on #{name} under topic dev/ is no bind gap", %{b: b} do
      p = Path.join(b.repo, unquote(rel))
      i = inp(b, %{write: [p], data_write: []})
      assert SelfTest.bind_gaps(i, Sandbox.build(i)) == []
    end
  end
end
