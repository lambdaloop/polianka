defmodule Polianka.Tools.FilesTest do
  use ExUnit.Case, async: true

  alias Polianka.Tools.Files

  @fixtures Path.expand("files", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "files_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    me = self()
    n = :counters.new(1, [])

    ctx = %{
      session_id: "s1",
      topic: "t1",
      repo: dir,
      cwd: dir,
      emit: fn type, node, payload, take -> send(me, {:ev, type, node, payload, take}) end,
      new_id: fn -> :counters.add(n, 1, 1); "id#{:counters.get(n, 1)}" end,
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

  test "draft writes the spec file and emits a build.gate", %{ctx: ctx, dir: dir} do
    assert {:ok, %{"text" => t, "details" => d}} = Files.call(ctx, "hub_spec", %{"op" => "draft", "title" => "Add widget"})
    refute t =~ "queued"
    assert d["created"]
    assert String.starts_with?(d["spec_path"], "dev/specs/")
    assert File.exists?(Path.join(dir, d["spec_path"]))
    assert Enum.any?(evs(), fn {t, _} -> t == "build.gate" end)
  end

  test "submit of an incomplete spec is refused", %{ctx: ctx} do
    {:ok, %{"details" => d}} = Files.call(ctx, "hub_spec", %{"op" => "draft", "title" => "Empty"})
    assert {:error, "refused: invalid_spec" <> _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => d["spec_path"]})
  end

  test "submit of a complete spec creates an approval ask; status reads it", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    good_spec(dir, rel)
    assert {:ok, %{"details" => _}} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    es = evs()
    assert Enum.any?(es, fn {t, _} -> t == "ask.created" end)
    assert Enum.any?(es, fn {t, _} -> t == "build.gate" end)
    assert {:ok, %{"text" => st}} = Files.call(ctx, "hub_spec", %{"op" => "status"})
    assert st =~ "widget"

    # resubmitting the same text while the ask is open is a noop (no second ask)
    assert {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    refute Enum.any?(evs(), fn {t, _} -> t == "ask.created" end)
  end

  test "human approval moves the gate to approved", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    good_spec(dir, rel)
    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    {_, ask} = Enum.find(evs(), fn {t, _} -> t == "ask.created" end)
    ask = Map.put_new(ask, "gate", %{"spec_path" => rel})
    assert %{"outcome" => o} = Files.on_spec_answered(ctx, ask, %{"actor" => "human", "option" => "approve"})
    assert o in ["approved", "approve"]
    assert Files.get(ctx, rel)["state"] == "approved"
    assert %{"outcome" => "ignored"} = Files.on_spec_answered(ctx, ask, %{"actor" => "agent", "option" => "approve"})
  end

  test "hub_fix submit records a fix and creates an ask; withdraw cancels it", %{ctx: ctx, dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def x, do: 1\nend\n")
    System.cmd("git", ["init", "-q"], cd: dir)
    File.write!(Path.join(dir, "fix.patch"), File.read!(Path.join(@fixtures, "small.patch")))
    assert {:ok, %{"details" => %{"fix" => "F1", "ask" => ask}}} =
             Files.call(ctx, "hub_fix", %{"root_cause" => "off by one", "diff_path" => "fix.patch"})
    assert Enum.any?(evs(), fn {t, _} -> t == "ask.created" end)
    assert {:ok, %{"details" => %{"cancel_ask" => ^ask}}} = Files.call(ctx, "hub_fix", %{"op" => "withdraw"})
    assert Enum.any?(evs(), fn {t, _} -> t == "ask.cancelled" end)
  end

  test "hub_fix refuses a missing root cause", %{ctx: ctx} do
    assert {:error, "refused: invalid" <> _} = Files.call(ctx, "hub_fix", %{"diff_path" => "x.patch"})
  end

  test "patch_stats counts files and lines" do
    st = Files.patch_stats(File.read!(Path.join(@fixtures, "small.patch")))
    assert st.files == ["lib/a.ex"]
    assert st.lines == 2
  end

  test "hub_studio version copies the artifact and posts; discard marks it", %{ctx: ctx, dir: dir} do
    File.write!(Path.join(dir, "draft.md"), "hello\n")
    assert {:ok, %{"details" => %{"v" => 1}}} = Files.call(ctx, "hub_studio", %{"set" => "intro", "path" => "draft.md"})
    es = evs()
    assert Enum.any?(es, fn {t, _} -> t == "post.created" end)
    assert Enum.any?(es, fn {t, _} -> t == "studio.version" end)
    assert {:ok, %{"details" => %{"discarded" => true}}} = Files.call(ctx, "hub_studio", %{"op" => "discard", "set" => "intro", "v" => 1})
    assert {:error, "refused: bad_name" <> _} = Files.call(ctx, "hub_studio", %{"set" => "Bad Name", "path" => "draft.md"})
  end
end
