defmodule Polianka.Tools.AdvertisedSnapshotTest do
  @moduledoc """
  The tool names each role is offered are pinned in snapshots/advertised.json. A tool added to or
  removed from a role fails here until the snapshot is updated on purpose (UPDATE_SNAPSHOT=1 mix test
  test/tools/advertised_snapshot_test.exs). Aliases stay callable, pruned tools stay refused, and the
  tools with no other test through Polianka.Tools.call/3 get one happy-path call each.
  """
  use ExUnit.Case, async: true

  alias Polianka.Tools
  alias Polianka.Tools.Defs

  @snap Path.join(__DIR__, "snapshots/advertised.json")
  @roles ~w(manager thread operator builder worker studio reviewer treevee_init)

  defp current, do: Map.new(@roles, &{&1, Enum.sort(Defs.names_for(&1))}) |> Map.put("_all", Enum.sort(Defs.names()))

  test "advertised tool names per role equal the checked-in snapshot" do
    now = current()

    if System.get_env("UPDATE_SNAPSHOT") == "1" do
      File.write!(@snap, JSON.encode!(now) |> to_string() |> Kernel.<>("\n"))
    end

    assert now == @snap |> File.read!() |> JSON.decode!()
  end

  test "counts per role" do
    c = current() |> Map.new(fn {k, v} -> {k, length(v)} end)

    assert c == %{
             "_all" => 42,
             "manager" => 35,
             "thread" => 31,
             "operator" => 31,
             "builder" => 32,
             "worker" => 24,
             "studio" => 31,
             "reviewer" => 11,
             "treevee_init" => 21
           }
  end

  test "studio sessions are offered the watch tools, so a job they start can be watched" do
    for n <- ~w(hub_watch hub_unwatch hub_watches), do: assert(n in Defs.names_for("studio"))
  end

  test "children never see hub_spawn, nobody sees an alias or a pruned tool" do
    for role <- @roles -- ["manager"], do: refute("hub_spawn" in Defs.names_for(role), role)
    for {_role, names} <- current(), n <- Defs.pruned() ++ ["hub_post", "hub_result"], do: refute(n in names)
  end

  describe "callable" do
    setup do
      dir = Path.join(System.tmp_dir!(), "adv_snap_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      me = self()

      ctx = %{
        session_id: "s_adv",
        topic: "t_adv",
        repo: dir,
        cwd: dir,
        outbox: fn f ->
          send(me, {:outbox, f})
          :ok
        end,
        core: fn f, _ ->
          send(me, {:core, f})
          {:ok, %{"text" => "ok", "details" => %{}}}
        end,
        cache: fn _tool, _args -> {:ok, %{"results" => []}, 5} end,
        emit: fn _t, _n, _p, _take -> :ok end
      }

      {:ok, ctx: ctx}
    end

    test "aliases are callable but not advertised", %{ctx: ctx} do
      for a <- ["hub_post", "hub_result"], do: assert(Defs.get(a), a)
      refute "hub_post" in Defs.names()

      assert {:ok, %{"text" => "hub_post: queued as " <> _}} =
               Tools.call(ctx, "hub_post", %{"takeaway" => "x", "level" => "fyi"})

      assert_received {:outbox, %{"tool" => "hub_post"}}
    end

    test "pruned tools are refused", %{ctx: ctx} do
      for p <- Defs.pruned(), do: assert({:error, "unknown tool " <> ^p} = Tools.call(ctx, p, %{}))
    end

    test "hub_suggest goes to core and returns its answer", %{ctx: ctx} do
      assert {:ok, _} = Tools.call(ctx, "hub_suggest", %{"title" => "t", "what" => "w", "why" => "y"})
      assert_received {:core, %{"tool" => "hub_suggest", "args" => %{"title" => "t"}}}
    end

    for {tool, args} <- [
          {"ledger_append", %{"type" => "fact", "text" => "f"}},
          {"ledger_supersede", %{"id" => "L_1", "entry" => %{"text" => "n"}, "reason" => "r"}},
          {"intent_begin", %{"action" => "custom", "details" => %{"summary" => "s"}}},
          {"intent_end", %{"id" => "i_1", "outcome" => "done"}}
        ] do
      test "#{tool} is queued once with its req_id", %{ctx: ctx} do
        tool = unquote(tool)
        assert {:ok, %{"text" => text}} = Tools.call(ctx, tool, unquote(Macro.escape(args)))
        assert_received {:outbox, %{"tool" => ^tool, "req_id" => id}}
        assert text == "#{tool}: queued as #{id}"
        refute_received {:outbox, _}
      end
    end

    test "hub_claim without evidence is stored as a note and says so", %{ctx: ctx} do
      assert {:ok, %{"text" => t}} = Tools.call(ctx, "hub_claim", %{"text" => "a claim"})
      assert t =~ "stored as a note"
      assert_received {:outbox, %{"tool" => "hub_post", "args" => %{"takeaway" => "a claim"}}}
    end

    test "hub_results is a read answered from the cache", %{ctx: ctx} do
      assert "hub_results" in Defs.reads()
      assert {:ok, _} = Tools.call(ctx, "hub_results", %{})
      refute_received {:outbox, _}
    end

    test "hub_fix withdraw with nothing open answers without error", %{ctx: ctx} do
      assert {:ok, %{"text" => "No open fix submission."}} = Tools.call(ctx, "hub_fix", %{"op" => "withdraw"})
    end
  end
end
