defmodule Polianka.PersistTest do
  use ExUnit.Case, async: true
  alias Polianka.Persist
  alias Polianka.Persist.Db

  @moduletag :tmp_dir

  test "put/get/update/delete: the value lives in edge_state.db, not in a file", %{tmp_dir: d} do
    f = Path.join(d, "sub/project_roots.json")
    v = %{"t" => ["/a"]}
    :ok = Persist.put(:project_roots, f, v)
    refute File.exists?(f)
    assert Persist.get(:project_roots, f) == v
    assert Persist.update(:project_roots, f, &Map.put(&1, "u", [])) == %{"t" => ["/a"], "u" => []}
    :ok = Persist.delete(:project_roots, f)
    assert Persist.get(:project_roots, f) == %{}
  end

  test "first get migrates the old file into the db and keeps it renamed, twice is the same", %{tmp_dir: d} do
    f = Path.join(d, "broker_grants.json")
    File.write!(f, ~s({"g1":{"state":"open"}}))
    assert %{"g1" => _} = Persist.get(:broker_grants, f)
    refute File.exists?(f)
    assert [m] = Path.wildcard(f <> ".migrated-*")
    assert File.read!(m) == ~s({"g1":{"state":"open"}})
    assert %{"g1" => _} = Persist.get(:broker_grants, f)
    assert Path.wildcard(f <> ".migrated-*") == [m]
  end

  test "an older row version goes through the kind's migrate", %{tmp_dir: d} do
    f = Path.join(d, "x.json")

    :persistent_term.put({Persist, :extra_kinds}, [
      %Persist.Kind{
        name: :t_versioned,
        version: 2,
        migrate: fn 1, body -> body |> JSON.decode!() |> Map.put("v2", true) |> JSON.encode!() end
      }
    ])

    on_exit(fn -> :persistent_term.erase({Persist, :extra_kinds}) end)
    :ok = Db.put(:t_versioned, f, 1, ~s({"a":1}))
    assert Persist.get(:t_versioned, f) == %{"a" => 1, "v2" => true}
  end

  test "garbage in the old file decodes to the default and is left alone", %{tmp_dir: d} do
    File.write!(Path.join(d, "g.json"), "not json")
    assert Persist.get(:broker_grants, Path.join(d, "g.json")) == %{}
    assert File.exists?(Path.join(d, "g.json"))
  end

  test "list finds request rows and files not migrated yet", %{tmp_dir: d} do
    File.write!(Path.join(d, "g.json"), ~s({"id":"g"}))
    Persist.put(:broker_request, Path.join(d, "b.json"), %{"id" => "b"})
    assert Persist.list(:broker_request, d) |> Enum.map(&Path.basename/1) == ["b.json", "g.json"]
  end

  test "unknown kind raises" do
    assert_raise ArgumentError, fn -> Persist.get(:nope, "/x") end
  end

  test "move carries a key to a new place", %{tmp_dir: d} do
    a = Path.join(d, "polianka-session.m.json")
    b = Path.join(d, "n/polianka-session.m.json")
    assert :none = Persist.move(:session_state, a, b)
    Persist.put(:session_state, a, %{"id" => "m"})
    assert :ok = Persist.move(:session_state, a, b)
    assert Persist.get(:session_state, a) == %{}
    assert Persist.get(:session_state, b) == %{"id" => "m"}
  end

  test "kinds do not block each other: a burst of coalesced writes and sync writes all finish", %{tmp_dir: d} do
    t0 = System.monotonic_time(:millisecond)

    tasks =
      for i <- 1..200 do
        Task.async(fn ->
          if rem(i, 2) == 0,
            do: Persist.put(:project_roots, Path.join(d, "p#{i}"), %{"i" => i}),
            else: Persist.put(:session_state, Path.join(d, "polianka-session.#{i}.json"), %{"i" => i})
        end)
      end

    assert Enum.all?(Task.await_many(tasks, 15_000), &(&1 == :ok))
    assert System.monotonic_time(:millisecond) - t0 < 10_000
    assert Persist.get(:session_state, Path.join(d, "polianka-session.1.json")) == %{"i" => 1}
  end

  test "a :sync write survives kill -9 right after it is acknowledged", %{tmp_dir: d} do
    db = Path.join(d, "kill.db")
    paths = Enum.flat_map(Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin")), &["-pa", &1])

    code =
      "{:ok, _} = Polianka.Persist.Db.start_link(path: #{inspect(db)}, name: :k); :ok = Polianka.Persist.Db.put(:session_state, \"k\", 1, \"{}\", :k); IO.puts(\"ACKED #\{System.pid()}\"); Process.sleep(:infinity)"

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        args: paths ++ ["-e", code]
      ])

    pid = wait_acked(port, "")
    # credo:disable-for-next-line
    {_, 0} = System.cmd("kill", ["-9", pid], env: [])
    assert_receive {^port, {:exit_status, _}}, 10_000
    {:ok, _} = Db.start_link(path: db, name: :k2)
    assert {:ok, {1, "{}"}} = Db.get(:session_state, "k", :k2)
  end

  defp wait_acked(port, acc) do
    receive do
      {^port, {:data, data}} ->
        acc = acc <> data

        case Regex.run(~r/ACKED (\d+)/, acc) do
          [_, pid] -> pid
          _ -> wait_acked(port, acc)
        end
    after
      60_000 -> flunk("no ack, got: " <> acc)
    end
  end
end
