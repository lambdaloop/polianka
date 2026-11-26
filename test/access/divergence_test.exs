defmodule Polianka.Access.DivergenceTest do
  @moduledoc """
  The sandbox and the tool gate must not disagree about what a session may write (spec 13): both read
  the one access record. Tagged `:access_divergence` so the set can run on its own.
  """
  use ExUnit.Case, async: true
  alias Polianka.Access
  alias Polianka.Guard.Policy
  alias Polianka.Sandbox.Session

  @moduletag :access_divergence
  @moduletag :tmp_dir

  @words ["**", "lib/**", "dev/specs/**", "notes.md", "/abs/elsewhere/**", "a/b", "."]

  defp norm(w, cwd), do: w |> String.replace(~r{(^|/)\*\*$}, "") |> Path.expand(cwd)

  defp sandbox_writes(acc, cwd, run, role) do
    inp = Session.input(id: "s", access: acc, cwd: cwd, repo: cwd, run: run, role: role, landlock: false)
    Enum.map(inp.access["write"], &norm(&1, cwd))
  end

  test "a declared write list gives the same folders to the sandbox and the tool gate", %{tmp_dir: d} do
    run = Path.join(d, "run")
    File.mkdir_p!(run)

    for n <- 0..40 do
      :rand.seed(:exsss, {n, 7, 13})
      words = @words |> Enum.shuffle() |> Enum.take(:rand.uniform(length(@words)))
      acc = %{"write" => words}
      gate = Policy.launch_writes(%{"access" => acc, "role" => "child"}, d) |> Enum.map(&norm(&1, d))
      assert Enum.sort(sandbox_writes(acc, d, run, "child")) == Enum.sort(gate), "words #{inspect(words)}"
    end
  end

  test "with a session name and worktree dirs the gate and the sandbox still list the same folders", %{tmp_dir: d} do
    run = Path.join(d, "run")
    wt = Path.join(d, "dev/worktrees")
    File.mkdir_p!(run)

    for n <- 0..20 do
      :rand.seed(:exsss, {n, 3, 5})
      words = @words |> Enum.shuffle() |> Enum.take(:rand.uniform(length(@words)))

      opts = [
        id: "s",
        access: %{"write" => words},
        cwd: d,
        repo: d,
        run: run,
        role: "child",
        landlock: false,
        name: "kid",
        topic_root: d,
        worktree_dirs: [wt]
      ]

      sandbox = Session.input(opts).access["write"] |> Enum.map(&norm(&1, d)) |> Enum.sort()
      gate = Policy.launch_writes(%{"access" => %{"write" => words}, "role" => "child"}, d, opts)
      assert Enum.sort(Enum.map(gate, &norm(&1, d))) == sandbox, "words #{inspect(words)}"
      assert Path.join(d, "dev/sessions/kid") in gate
      assert wt in gate
    end
  end

  test "Policy.effective is what the sandbox bind list is built from", %{tmp_dir: d} do
    run = Path.join(d, "run")
    File.mkdir_p!(run)
    opts = [id: "s", access: %{"write" => ["lib/**"]}, cwd: d, repo: d, run: run, name: "kid", landlock: false]
    rec = Session.record(opts)
    assert %Access.Record{} = rec

    assert Enum.sort(Enum.map(Session.input(opts).access["write"], &norm(&1, d))) ==
             Enum.sort(Enum.map(rec.write, &norm(&1, d)))
  end

  test "the gate's writable roots are exactly the record's", %{tmp_dir: d} do
    acc = %{"write" => ["lib/**", "/abs/x/**"], "data_write" => ["/abs/data"]}
    rec = Access.from_declared(acc, d, d)
    assert Policy.from_record(rec).write == Access.writable(rec)
    assert Policy.launch_writes(%{"access" => acc, "role" => "child"}, d) == Access.writable(rec)
  end

  test "managers and roots without an access map write nothing; a child writes its cwd", %{tmp_dir: d} do
    assert Policy.launch_writes(%{"role" => "manager"}, d) == []
    assert Policy.launch_writes(%{"role" => "root"}, d) == []
    assert Policy.launch_writes(%{"role" => "child"}, d) == [d]
  end

  test "write: false is empty for both", %{tmp_dir: d} do
    run = Path.join(d, "run")
    File.mkdir_p!(run)
    acc = %{"write" => false}
    assert Policy.launch_writes(%{"access" => acc, "role" => "root"}, d) == []
    assert sandbox_writes(acc, d, run, "root") == []
  end
end
