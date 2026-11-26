defmodule Polianka.Rel.EnvShTest do
  use ExUnit.Case, async: true

  # bug status #20 (db7afaf): a release copied off the checkout still loads the pixi OpenSSL,
  # because env.sh uses the checkout path baked in at build time, not RELEASE_ROOT/../../..
  @tag :tmp_dir
  test "env.sh puts the baked checkout's pixi lib on LD_LIBRARY_PATH", %{tmp_dir: tmp} do
    root = Path.join(tmp, "checkout")
    File.mkdir_p!(Path.join(root, ".pixi/envs/default/lib"))
    rel = Path.join(tmp, "node-local/a/b/rel")
    File.mkdir_p!(rel)

    script = Path.join(tmp, "env.sh")
    prev = System.get_env("PE_ROOT")
    System.put_env("PE_ROOT", root)

    body =
      try do
        EEx.eval_file(Path.expand("../../rel/env.sh.eex", __DIR__))
      after
        if prev, do: System.put_env("PE_ROOT", prev), else: System.delete_env("PE_ROOT")
      end

    File.write!(script, body <> ~s(\necho "LD=$LD_LIBRARY_PATH"\n))

    env = [
      {"PE_ROOT", nil},
      {"RELEASE_ROOT", rel},
      {"RELEASE_COOKIE", "x"},
      {"LD_LIBRARY_PATH", nil},
      {"POLIANKA_DATA", Path.join(tmp, "data")}
    ]

    {out, 0} = System.cmd("sh", [script], env: env)
    assert out =~ "LD=" <> Path.join(root, ".pixi/envs/default/lib")
  end
end
