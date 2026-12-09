defmodule Polianka.HotLoad.DecideTest do
  use ExUnit.Case, async: true
  alias Polianka.HotLoad.Decide

  defmodule S, do: defstruct([:a, :b])

  describe "preload" do
    test "plain module loads; app callback and supervisors restart" do
      assert {:ok, Foo} = Decide.preload(%{mod: Foo, loaded?: true})
      assert {:restart, "Polianka.Application: application callback"} = Decide.preload(%{mod: Polianka.Application})
      assert {:restart, _} = Decide.preload(%{mod: Sup, behaviours: [Supervisor]})
    end

    test "explicit @vsn change on a process module restarts, md5 vsn does not" do
      assert {:restart, r} =
               Decide.preload(%{mod: G, loaded?: true, behaviours: [GenServer], old_vsn: [1], new_vsn: [2]})

      assert r =~ "@vsn changed"
      big = 123_456_789_012_345

      assert {:ok, G} =
               Decide.preload(%{mod: G, loaded?: true, behaviours: [GenServer], old_vsn: [big], new_vsn: [big + 1]})
    end

    test "struct keys changed while processes hold it: refuse unless the holder has code_change/3" do
      base = %{
        mod: S,
        loaded?: true,
        old_struct: [:a, :b],
        new_struct: [:a, :c],
        live_structs: %{S => [{self(), Holder}]}
      }

      assert {:restart, r} = Decide.preload(base)
      assert r =~ "struct keys changed (+[:c] -[:b])" and r =~ "Holder" and r =~ "no code_change/3"
      assert {:ok, S} = Decide.preload(Map.put(base, :code_change?, [Holder]))
      # nobody holds it, or keys unchanged (order only): fine
      assert {:ok, S} = Decide.preload(%{base | live_structs: %{}})
      assert {:ok, S} = Decide.preload(%{base | new_struct: [:b, :a]})
      # struct removed while held
      assert {:restart, _} = Decide.preload(%{base | new_struct: nil})
    end

    test "old code still running restarts; preload_all collects reasons" do
      assert {:restart, _} = Decide.preload(%{mod: X, loaded?: true, old_code_blocked?: true})
      assert {:ok, [A, B]} = Decide.preload_all([%{mod: A}, %{mod: B}])
      assert {:restart, [_]} = Decide.preload_all([%{mod: A}, %{mod: Polianka.Application}])
    end
  end

  test "structs_in / live_structs find structs nested in process state" do
    st = %{x: %S{a: 1}, l: [{:ok, %URI{}}], deep: %{a: %{b: %{c: %{d: %S{}}}}}}
    found = Decide.structs_in(st)
    assert S in found and URI in found
    assert %{S => [{:p1, Owner}]} = Decide.live_structs([{:p1, Owner, st}, {:p2, Other, %{}}], [S])
    assert Decide.struct_keys(%S{}) == [:a, :b]
  end

  test "structs_in reads the proper head of an improper list instead of crashing" do
    assert Decide.structs_in([%S{}, 1 | :tail]) == MapSet.new([S])
    assert Decide.structs_in([1, 2 | :tail]) == MapSet.new()
    long = Enum.reduce(1..80, :tail, fn _, acc -> [%S{} | acc] end)
    assert S in Decide.structs_in(long)
  end

  describe "watch verdict" do
    test "stale closures and old state shapes restart at once" do
      assert {:restart, [r]} =
               Decide.watch_verdict(
                 [
                   {:error, "GenServer X terminating ** (BadFunctionError) function #Function<0.1/0 in Foo> is invalid"}
                 ],
                 true
               )

      assert r =~ "BadFunctionError"

      assert {:restart, [r]} =
               Decide.watch_verdict([{:error, "crash_reason: {%KeyError{key: :new_field}, []}"}], :unknown)

      assert r =~ "KeyError"
      assert {:restart, _} = Decide.watch_verdict([{:error, "{:badkey, :foo}"}], true)
    end

    test "health failure restarts; a few unrelated errors do not, a burst does" do
      assert {:restart, ["health check failed"]} = Decide.watch_verdict([], false)
      assert :ok = Decide.watch_verdict([{:warning, "KeyError"}, {:error, "timeout talking to edge"}], true)
      assert {:restart, [r]} = Decide.watch_verdict(List.duplicate({:error, "boom"}, 3), true)
      assert r =~ "3 Logger errors"
    end

    test "undef only counts as fatal for a module that was loaded" do
      ev = {:error, "** (UndefinedFunctionError) function Polianka.Foo.bar/1 is undefined"}
      assert {:restart, _} = Decide.watch_verdict([ev], true, [Polianka.Foo])
      assert :ok = Decide.watch_verdict([ev], true, [Polianka.Other])
    end
  end

  test "Watch records Logger errors and turns them into a verdict" do
    require Logger
    Polianka.HotLoad.Watch.start(5, [Polianka.Foo])
    on_exit(&Polianka.HotLoad.Watch.stop/0)
    assert :ok = Polianka.HotLoad.Watch.verdict(true)
    Logger.error("** (KeyError) key :shape not found in: %{}")
    Process.sleep(50)
    assert {:restart, [r]} = Polianka.HotLoad.Watch.verdict(true)
    assert r =~ "KeyError"
  end
end
