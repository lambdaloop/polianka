defmodule Polianka.Persist.KindsTest do
  @moduledoc """
  Every declared Persist kind round-trips one sample value. `store: :file` kinds keep their path and bytes
  (a person or another program reads the file in place), the rest live in edge_state.db and leave no file.
  A kind added without a sample here fails the coverage test.
  """
  use ExUnit.Case, async: true
  alias Polianka.Persist

  @moduletag :tmp_dir

  @map %{"a" => 1, "b" => ["x"]}

  # kind => {bytes written (file kinds), value read back}
  @file_samples %{
    sidebar_pref: {:erlang.term_to_binary(%{v: 1, side: :left}), %{v: 1, side: :left}},
    thread_themes: {:erlang.term_to_binary(%{"t" => ["blue"]}), %{"t" => ["blue"]}},
    thread_desc: {:erlang.term_to_binary(%{"t" => "d"}), %{"t" => "d"}},
    inbox_human: {~s({"k":{"until":5}}), %{"k" => %{"until" => 5}}},
    blob_pins: {~s(["abc","def"]), ["abc", "def"]},
    growth_history: {~s([{"t":1,"bytes":2}]), [%{"t" => 1, "bytes" => 2}]},
    drill_result: {~s({"ok":true,"at":"2026-01-01"}), %{"ok" => true, "at" => "2026-01-01"}},
    task_build: {~s({"state":"built"}), %{"state" => "built"}},
    run_file: {"12345 678\n", "12345 678\n"},
    land_job: {~s({"id":"l_1","state":"landed"}), %{"id" => "l_1", "state" => "landed"}}
  }

  @db_kinds [
    :broker_grants,
    :project_roots,
    :approval_modes,
    :broker_request,
    :root_state,
    :actions_state,
    :session_state,
    :watch_wake,
    :hub_settings,
    :access_intents
  ]

  test "every declared kind has a sample here" do
    declared = Enum.map(Persist.kinds(), & &1.name) |> Enum.sort()
    assert declared == Enum.sort(@db_kinds ++ Map.keys(@file_samples))
  end

  test "store: :file kinds keep path and bytes", %{tmp_dir: d} do
    for {kind, {bytes, value}} <- @file_samples do
      assert Persist.kind!(kind).store == :file
      f = Path.join(d, "#{kind}/file")
      assert Persist.get(kind, f) == Persist.kind!(kind).default
      assert :ok = Persist.put_bytes(kind, f, bytes)
      assert File.read!(f) == bytes, "#{kind} bytes"
      assert Persist.get(kind, f) == value, "#{kind} value"
      assert Persist.put_bytes(kind, f, bytes) == :ok
      refute Enum.any?(Path.wildcard(Path.join(d, "#{kind}/*")), &String.contains?(&1, ".tmp")), "#{kind} temp left"
    end
  end

  test "db kinds round trip and leave no file", %{tmp_dir: d} do
    for kind <- @db_kinds do
      f = Path.join(d, "#{kind}.json")
      assert Persist.kind!(kind).store == :sqlite
      assert :ok = Persist.put(kind, f, @map)
      refute File.exists?(f), "#{kind} wrote a file"
      assert Persist.get(kind, f) == @map, "#{kind} value"
    end
  end

  test "the raw writers of the old Persist API are transitional shims, hidden from the docs and not used by lib/" do
    Code.ensure_loaded!(Persist)

    for {fun, arity} <- [
          write_file: 2,
          write_file!: 2,
          write_plain: 2,
          write_plain!: 2,
          append: 2,
          append!: 2,
          rename: 2,
          rename!: 2
        ] do
      # code loaded before an upgrade (a running Actions.Runner) still calls them: a hot load must not remove them
      assert function_exported?(Persist, fun, arity),
             "Persist.#{fun}/#{arity} is gone: a running old module would crash"
    end

    used =
      for f <- Path.wildcard("lib/**/*.ex"),
          f != "lib/polianka/persist.ex",
          f != "lib/mix/tasks/polianka.lint.ex",
          src = File.read!(f),
          Regex.match?(~r/Persist\.(write_file|write_plain|append|rename)!?\(/, src),
          do: f

    assert used == [], "lib/ calls a transitional Persist helper (use Persist.Raw): #{inspect(used)}"
  end

  @tag :tmp_dir
  test "list is the flat listing of one directory: db rows and unmigrated files, nested keys excluded", %{tmp_dir: d} do
    File.mkdir_p!(Path.join(d, "sub"))
    File.write!(Path.join(d, "file.json"), JSON.encode!(%{"state" => "done"}))
    assert :ok = Persist.put(:broker_request, Path.join(d, "row.json"), %{"state" => "done"})
    assert :ok = Persist.put(:broker_request, Path.join([d, "sub", "deep.json"]), %{"state" => "done"})

    assert Persist.list(:broker_request, d) == [Path.join(d, "file.json"), Path.join(d, "row.json")]
  end
end
