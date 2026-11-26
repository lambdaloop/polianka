defmodule Polianka.GuardLiveStateTest do
  use ExUnit.Case, async: false

  @tag :tmp_dir
  test "a manager (root?) may write the live data dir: granted access is the only rule", %{tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    prev = Application.get_env(:polianka, :blocklist)
    Polianka.Config.put_test(:blocklist, deny: [data], read_only: [])

    on_exit(fn ->
      if prev,
        do: Polianka.Config.put_test(:blocklist, prev),
        else: Polianka.Config.delete_test(:blocklist)
    end)

    pol = %{root?: true, repo: dir, home: dir, tmp: Path.join(dir, "tmp")}
    assert Polianka.Guard.decide(pol, "write", %{"path" => Path.join(data, "core.db")}, dir) == :allow
    assert Polianka.Guard.decide(pol, "bash", %{"command" => "sqlite3 #{data}/core.db .tables"}, dir) == :allow
  end
end
