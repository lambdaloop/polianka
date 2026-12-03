defmodule Polianka.Tools.SpecManagerTest do
  # Build spec cards: the topic manager may approve or reject a submitted spec (setting on, the default);
  # Lili's undo sends an approved spec back to her as a new card the manager cannot approve.
  use ExUnit.Case, async: true

  alias Polianka.Tools.Files
  alias Polianka.Tools.Files.SpecReopen

  @fixtures Path.expand("files", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "spec_manager_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    me = self()
    n = :counters.new(1, [])

    ctx = %{
      session_id: "s1",
      topic: "t1",
      repo: dir,
      cwd: dir,
      emit: fn type, node, payload, take -> send(me, {:ev, type, node, payload, take}) end,
      new_id: fn ->
        :counters.add(n, 1, 1)
        "id#{:counters.get(n, 1)}"
      end,
      now: fn -> "2026-11-22T00:00:00Z" end
    }

    {:ok, ctx: ctx, dir: dir}
  end

  defp evs do
    receive do
      {:ev, t, _n, p, _} -> [{t, p} | evs()]
    after
      0 -> []
    end
  end

  defp good_spec(dir, rel) do
    File.mkdir_p!(Path.dirname(Path.join(dir, rel)))
    File.write!(Path.join(dir, rel), File.read!(Path.join(@fixtures, "good_spec.md")))
  end

  defp submitted_ask(ctx, dir, rel) do
    good_spec(dir, rel)
    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    {_, ask} = Enum.find(evs(), fn {t, _} -> t == "ask.created" end)
    Map.put_new(ask, "gate", %{"spec_path" => rel})
  end

  test "a submitted spec waits for the manager's decision, never for Lili, also when re-submitted", %{
    ctx: ctx,
    dir: dir
  } do
    rel = "dev/specs/gadget.md"
    good_spec(dir, rel)
    assert {:ok, %{"text" => text}} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    assert text =~ "for the manager's approval"
    refute text =~ "Lili"

    assert {:ok, %{"text" => again}} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    assert again =~ "still open"
    refute again =~ "Lili"
  end

  @manager %{"actor" => "manager", "via" => "delegation", "specs_to_manager" => true}

  test "the manager approves a submitted spec when the setting is on, and the record names the manager",
       %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    ask = submitted_ask(ctx, dir, rel)

    assert %{"outcome" => o} = Files.on_spec_answered(ctx, ask, Map.put(@manager, "option", "approve"))
    assert o in ["approved", "approve"]
    assert Files.get(ctx, rel)["state"] == "approved"
    assert Enum.any?(evs(), fn {_, p} -> p["by"] == "manager" end)
  end

  test "a manager answer is ignored when the setting is off (no specs_to_manager flag)", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    ask = submitted_ask(ctx, dir, rel)
    manager_off = %{"actor" => "manager", "via" => "delegation", "option" => "approve"}

    assert %{"outcome" => "ignored"} = Files.on_spec_answered(ctx, ask, manager_off)
    refute Files.get(ctx, rel)["state"] == "approved"
  end

  test "a manager answer without the delegation route is ignored", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    ask = submitted_ask(ctx, dir, rel)
    no_via = %{"actor" => "manager", "specs_to_manager" => true, "option" => "approve"}

    assert %{"outcome" => "ignored"} = Files.on_spec_answered(ctx, ask, no_via)
    refute Files.get(ctx, rel)["state"] == "approved"
  end

  test "an agent answer is still ignored, even with the setting on", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    ask = submitted_ask(ctx, dir, rel)
    agent = Map.put(@manager, "actor", "agent") |> Map.put("option", "approve")

    assert %{"outcome" => "ignored"} = Files.on_spec_answered(ctx, ask, agent)
  end

  test "a card that Lili sent back is decided by Lili only, not the manager", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    ask = submitted_ask(ctx, dir, rel)
    reopened = Map.put(ask, "reopened", true)

    assert %{"outcome" => "ignored"} = Files.on_spec_answered(ctx, reopened, Map.put(@manager, "option", "approve"))
    refute Files.get(ctx, rel)["state"] == "approved"
  end

  test "Lili's undo sends an approved spec back as a new card, and the old card can't be undone twice",
       %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    ask = submitted_ask(ctx, dir, rel)
    assert %{"outcome" => _} = Files.on_spec_answered(ctx, ask, Map.merge(@manager, %{"option" => "approve"}))
    assert Files.get(ctx, rel)["state"] == "approved"
    _ = evs()

    assert {:ok, new_id} = SpecReopen.reopen(ctx, rel, ask["id"])
    assert is_binary(new_id) and new_id != ask["id"]
    assert Files.get(ctx, rel)["state"] == "submitted"

    assert Enum.any?(evs(), fn {t, p} -> t == "ask.created" and p["reopened"] == true end)

    # the approved card is no longer the one the spec points to: a second undo is refused
    assert {:error, _} = SpecReopen.reopen(ctx, rel, ask["id"])
  end

  test "Lili's undo card reaches the manager, whose only option is to reject it", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    ask = submitted_ask(ctx, dir, rel)
    assert %{"outcome" => _} = Files.on_spec_answered(ctx, ask, Map.merge(@manager, %{"option" => "approve"}))
    _ = evs()

    assert {:ok, _} = SpecReopen.reopen(ctx, rel, ask["id"])
    {_, undo} = Enum.find(evs(), fn {t, p} -> t == "ask.created" and p["reopened"] == true end)
    assert undo["route"] == "manager"
    assert undo["refusal"] =~ "undone"
    assert Enum.map(undo["options"], & &1["id"]) == ["reject"]
  end

  test "the manager may reject a card Lili sent back, but not approve it", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    ask = submitted_ask(ctx, dir, rel)
    reopened = Map.put(ask, "reopened", true)

    assert %{"outcome" => o} = Files.on_spec_answered(ctx, reopened, Map.put(@manager, "option", "reject"))
    assert o != "ignored"

    assert %{"outcome" => "ignored"} = Files.on_spec_answered(ctx, reopened, Map.put(@manager, "option", "approve"))
  end
end
