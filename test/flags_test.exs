defmodule Polianka.FlagsTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Flags}

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-flags-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :"flags_store_#{System.unique_integer([:positive])}"
    start_supervised!({EventStore, path: Path.join(dir, "core.db"), name: store, backups_dir: Path.join(dir, "b")})
    flag = :"flag_test_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      :persistent_term.erase({Flags, flag})
      File.rm_rf(dir)
    end)

    %{store: store, flag: flag}
  end

  test "an unknown flag is off everywhere", %{flag: flag} do
    refute Flags.on?("t1", flag)
  end

  test "set flips one topic only and back", %{store: store, flag: flag} do
    assert :ok = Flags.set(flag, "t1", true, store)
    assert Flags.on?("t1", flag)
    refute Flags.on?("t2", flag)
    assert :ok = Flags.set(flag, "t1", false, store)
    refute Flags.on?("t1", flag)
  end

  test "load restores the latest state per topic from flag.changed events", %{store: store, flag: flag} do
    :ok = Flags.set(flag, "t1", true, store)
    :ok = Flags.set(flag, "t2", true, store)
    :ok = Flags.set(flag, "t2", false, store)
    :persistent_term.erase({Flags, flag})
    refute Flags.on?("t1", flag)

    assert :ok = Flags.load(store)
    assert Flags.on?("t1", flag)
    refute Flags.on?("t2", flag)
  end

  test "set writes a flag.changed event", %{store: store, flag: flag} do
    :ok = Flags.set(flag, "t1", true, store)

    assert {:ok, [%{"type" => "flag.changed", "payload" => %{"flag" => f, "topic" => "t1", "on" => true}}]} =
             EventStore.read(store, Flags.topic(), 0, 10)

    assert f == Atom.to_string(flag)
  end

  test "expired/2 lists flags past remove_by" do
    flags = %{
      old: %{default: false, owner_step: "99", remove_by: ~D[2026-01-01]},
      fresh: %{default: false, owner_step: "99", remove_by: ~D[2026-12-31]}
    }

    assert Flags.expired(flags, ~D[2026-06-01]) == [:old]
  end

  test "strict_no_autostart is registered, owned by B1 and off for every topic" do
    assert %{default: false, owner_step: "B1"} = Flags.registry().strict_no_autostart
    refute Flags.on?("t1", :strict_no_autostart)
    refute Flags.on?("core", :strict_no_autostart)
  end

  test "no registered flag is past its remove_by date" do
    assert Flags.expired() == [], "flags past remove_by must be deleted: #{inspect(Flags.expired())}"
  end
end
