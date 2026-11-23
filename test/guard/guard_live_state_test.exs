defmodule Polianka.GuardLiveStateTest do
  use ExUnit.Case, async: false

  @tag :tmp_dir
  test "a manager (root?) without bwrap still cannot write the live data dir", %{tmp_dir: dir} do
    data = Path.join(dir, "data"); File.mkdir_p!(data)
    prev = Application.get_env(:polianka, :blocklist)
    Application.put_env(:polianka, :blocklist, deny: [data], read_only: [])
    on_exit(fn -> if prev, do: Application.put_env(:polianka, :blocklist, prev), else: Application.delete_env(:polianka, :blocklist) end)
    pol = %{root?: true, repo: dir, home: dir, tmp: Path.join(dir, "tmp")}
    assert {:block, m} = Polianka.Guard.decide(pol, "write", %{"path" => Path.join(data, "core.db")}, dir)
    assert m =~ "live hub state"
    assert {:block, _} = Polianka.Guard.decide(pol, "bash", %{"command" => "sqlite3 #{data}/core.db 'delete from events'"}, dir)
    assert Polianka.Guard.decide(pol, "write", %{"path" => Path.join(dir, "notes.md")}, dir) == :allow
  end
end
