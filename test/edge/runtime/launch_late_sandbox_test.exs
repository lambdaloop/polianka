defmodule Polianka.Edge.Runtime.LaunchLateSandboxTest do
  # A session without a saved cwd (first launch) must still get its access record in its sandbox input
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime.Launch

  setup do
    Application.put_env(:polianka, :sandbox, true)
    on_exit(fn -> Application.delete_env(:polianka, :sandbox) end)
  end

  @tag :tmp_dir
  test "the sandbox input of a first launch carries the session access record", %{tmp_dir: tmp} do
    repo = Path.join(tmp, "repo")
    cwd = Path.join([repo, "dev", "sessions", "w1"])
    File.mkdir_p!(cwd)
    File.mkdir_p!(Path.join([repo, ".pi"]))
    out = Path.join(repo, "out")

    s = %{
      "id" => "w1",
      "topic" => "t1",
      "role" => "worker",
      "name" => "w1",
      "access" => %{"write" => [out], "cwd" => cwd}
    }

    opts0 = [id: "w1", topic: "t1", role: "worker", home: Path.join(tmp, "home"), run: Path.join(tmp, "run")]
    {opts, _} = Launch.late_sandbox(opts0, [repo: repo], s, cwd)

    assert opts[:cwd] == cwd
    assert %{access: access} = opts[:sandbox]
    assert Enum.any?(access["write"] || [], &String.ends_with?(&1, "/out"))
  end
end
