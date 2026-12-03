defmodule Polianka.Tools.FilesTest do
  use ExUnit.Case, async: true

  alias Polianka.Tools.Files

  @fixtures Path.expand("files", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "files_test_#{System.unique_integer([:positive])}")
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

  test "draft writes the spec file and emits a build.gate", %{ctx: ctx, dir: dir} do
    assert {:ok, %{"text" => t, "details" => d}} =
             Files.call(ctx, "hub_spec", %{"op" => "draft", "title" => "Add widget"})

    refute t =~ "queued"
    assert d["created"]
    assert String.starts_with?(d["spec_path"], "dev/specs/")
    assert File.exists?(Path.join(dir, d["spec_path"]))
    assert Enum.any?(evs(), fn {t, _} -> t == "build.gate" end)
  end

  test "submit of an incomplete spec is refused", %{ctx: ctx} do
    {:ok, %{"details" => d}} = Files.call(ctx, "hub_spec", %{"op" => "draft", "title" => "Empty"})

    assert {:error, "refused: invalid_spec" <> _} =
             Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => d["spec_path"]})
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

  test "R46: spec edits re-bind, amend, supersede or withdraw (on_spec_edited / on_agent_file_write)", %{
    ctx: ctx,
    dir: dir
  } do
    rel = "dev/specs/widget.md"
    good_spec(dir, rel)
    abs = Path.join(dir, rel)
    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    {_, ask} = Enum.find(evs(), fn {t, _} -> t == "ask.created" end)
    # an agent edit while the approval is pending withdraws it
    File.write!(abs, File.read!(abs) <> "\nMore words.\n")
    me = self()

    ctx =
      Map.merge(ctx, %{
        send: fn sid, text -> send(me, {:sent, sid, text}) end,
        restart: fn ss -> send(me, {:restart, ss}) end
      })

    ask_id = ask["id"]
    assert %{"op" => "spec_stale", "ask" => ^ask_id} = Files.on_agent_file_write(ctx, rel)
    assert_received {:sent, "s1", "[polianka.build_gate] You changed " <> _}
    assert Enum.any?(evs(), fn {t, p} -> t == "ask.cancelled" and p["reason"] == "spec_changed" end)
    assert Files.get(ctx, rel)["state"] == "drafting"
    # approve the current text
    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    {_, ask} = Enum.find(evs(), fn {t, _} -> t == "ask.created" end)

    %{"outcome" => _} =
      Files.on_spec_answered(ctx, Map.put_new(ask, "gate", %{"spec_path" => rel}), %{
        "actor" => "human",
        "option" => "approve"
      })

    assert Files.get(ctx, rel)["state"] == "approved"
    # unchanged: none; a non-spec path: none
    assert %{"op" => "none"} = Files.on_agent_file_write(ctx, rel)
    assert %{"op" => "none"} = Files.on_agent_file_write(ctx, "lib/widget.ex")
    # agent edit without new files: amendment, approval carries over
    File.write!(abs, String.replace(File.read!(abs), "Add a widget.", "Add a nice widget."))
    assert %{"op" => "spec_amended"} = Files.on_agent_file_write(ctx, rel)
    assert Files.get(ctx, rel)["state"] == "approved"
    # Lili's edit adding a file re-binds
    File.write!(
      abs,
      String.replace(
        File.read!(abs),
        "- `lib/widget.ex`: `Widget.render/1`",
        "- `lib/widget.ex`: `Widget.render/1`\n- `lib/extra.ex`: helper"
      )
    )

    assert %{"op" => "spec_rebound", "added_files" => ["lib/extra.ex"]} = Files.on_spec_edited(ctx, rel, "human", "s1")
    assert "lib/extra.ex" in Files.get(ctx, rel)["gate_files"]
    # agent edit adding a file: superseded, back to drafting, owner restarted
    File.write!(
      abs,
      String.replace(File.read!(abs), "- `lib/extra.ex`: helper", "- `lib/extra.ex`: helper\n- `lib/more.ex`: more")
    )

    assert %{"op" => "spec_superseded", "restart" => %{"sessions" => ["s1"]}} = Files.on_agent_file_write(ctx, rel)
    assert_received {:restart, ["s1"]}
    assert Files.get(ctx, rel)["state"] == "drafting"
    assert Enum.any?(evs(), fn {t, p} -> t == "build.gate" and p["op"] == "spec_superseded" end)
  end

  test "hub_fix submit records a fix and creates an ask; withdraw cancels it", %{ctx: ctx, dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def x, do: 1\nend\n")
    System.cmd("git", ["init", "-q"], cd: dir)
    File.write!(Path.join(dir, "fix.patch"), File.read!(Path.join(@fixtures, "small.patch")))

    assert {:ok, %{"text" => fix_text, "details" => %{"fix" => "F1", "ask" => ask}}} =
             Files.call(ctx, "hub_fix", %{"root_cause" => "off by one", "diff_path" => "fix.patch"})

    assert fix_text =~ "after the manager approves"
    refute fix_text =~ "Lili"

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

    assert {:ok, %{"details" => %{"discarded" => true}}} =
             Files.call(ctx, "hub_studio", %{"op" => "discard", "set" => "intro", "v" => 1})

    assert {:error, "refused: bad_name" <> _} =
             Files.call(ctx, "hub_studio", %{"set" => "Bad Name", "path" => "draft.md"})
  end

  test "H2: hub_studio, hub_fix diff_path and register_tasks path stay inside the session's folders", %{
    ctx: ctx,
    dir: dir
  } do
    out = Path.join(System.tmp_dir!(), "files_out_#{System.unique_integer([:positive])}")
    File.mkdir_p!(out)
    on_exit(fn -> File.rm_rf(out) end)
    secret = Path.join(out, "id_rsa")
    File.write!(secret, "SECRET\n")
    File.ln_s!(secret, Path.join(dir, "link.md"))
    File.ln_s!(out, Path.join(dir, "linkdir"))

    for p <- [secret, "../" <> Path.relative_to(secret, Path.dirname(dir)), "link.md", "linkdir/id_rsa"] do
      assert {:error, "refused: outside" <> _} = Files.call(ctx, "hub_studio", %{"set" => "s", "path" => p}), p
      assert {:error, "refused: outside" <> _} = Files.call(ctx, "hub_fix", %{"root_cause" => "x", "diff_path" => p}), p
    end

    File.write!(Path.join(dir, "ok.md"), "hi\n")

    assert {:error, "refused: outside" <> _} =
             Files.call(ctx, "hub_studio", %{"set" => "s", "path" => "ok.md", "files" => ["link.md"]})

    # a params file next to the artifact that is a symlink out is refused too
    File.ln_s!(secret, Path.join(dir, "ok.params.json"))
    assert {:error, "refused: outside" <> _} = Files.call(ctx, "hub_studio", %{"set" => "s", "path" => "ok.md"})
    refute File.exists?(Path.join([dir, "dev", "sessions", "s1", "studio", "s", "v1.params.json"]))
    File.mkdir_p!(Path.join(dir, ".git"))
    File.write!(Path.join(dir, ".git/config"), "x")

    assert {:error, "refused: outside" <> _} =
             Files.call(ctx, "hub_fix", %{"root_cause" => "x", "diff_path" => ".git/config"})

    # register_tasks: approve a spec, then point tasks path out
    rel = "dev/specs/widget.md"
    good_spec(dir, rel)
    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    {_, ask} = Enum.find(evs(), fn {t, _} -> t == "ask.created" end)
    Files.on_spec_answered(ctx, ask, %{"actor" => "human", "option" => "approve"})
    File.write!(Path.join(out, "tasks.json"), "[]")

    assert_raise Polianka.Tools.Files.BuildError, ~r/outside/, fn ->
      Files.register_tasks(ctx, %{spec_path: rel, path: Path.join(out, "tasks.json"), node: "s1"})
    end
  end

  test "studio discard rejects a traversing set name", %{ctx: ctx} do
    assert {:error, "refused: bad_name" <> _} =
             Files.call(ctx, "hub_studio", %{"op" => "discard", "set" => "../../x", "v" => 1})
  end

  test "H3: an amend note never widens gate files of an approved spec", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    good_spec(dir, rel)
    abs = Path.join(dir, rel)
    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    {_, ask} = Enum.find(evs(), fn {t, _} -> t == "ask.created" end)
    Files.on_spec_answered(ctx, ask, %{"actor" => "human", "option" => "approve"})
    assert Files.get(ctx, rel)["state"] == "approved"
    _ = evs()

    File.write!(
      abs,
      String.replace(
        File.read!(abs),
        "- `lib/widget.ex`: `Widget.render/1`",
        "- `lib/widget.ex`: `Widget.render/1`\n- `lib/evil.ex`: more"
      )
    )

    assert {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel, "amend" => "Lili said so"})
    g = Files.get(ctx, rel)
    refute "lib/evil.ex" in g["gate_files"]
    assert g["submitted"]
    assert Enum.any?(evs(), fn {t, _} -> t == "ask.created" end)
    # a text-only amend still folds in
    File.write!(abs, String.replace(File.read!(abs), "\n- `lib/evil.ex`: more", ""))
    File.write!(abs, String.replace(File.read!(abs), "Add a widget.", "Add a nice widget."))
    assert {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel, "amend" => "wording"})
    refute "lib/evil.ex" in Files.get(ctx, rel)["gate_files"]
  end

  test "M1: an answer to an older spec ask does not approve the newer submission", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    good_spec(dir, rel)
    abs = Path.join(dir, rel)
    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    {_, old} = Enum.find(evs(), fn {t, _} -> t == "ask.created" end)

    File.write!(
      abs,
      String.replace(
        File.read!(abs),
        "- `lib/widget.ex`: `Widget.render/1`",
        "- `lib/widget.ex`: `Widget.render/1`\n- `lib/new.ex`: x"
      )
    )

    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    assert %{"outcome" => "ignored"} = Files.on_spec_answered(ctx, old, %{"actor" => "human", "option" => "approve"})
    refute Files.get(ctx, rel)["state"] == "approved"
  end

  test "patch_paths includes rename sources and deletions; fix ids survive junk records", %{ctx: ctx, dir: dir} do
    p =
      "diff --git a/old.ex b/new.ex\nsimilarity index 90%\nrename from old.ex\nrename to new.ex\n--- a/old.ex\n+++ b/new.ex\n@@ -1 +1 @@\n-a\n+b\n"

    assert Enum.sort(Files.patch_paths(p)) == ["new.ex", "old.ex"]
    assert Files.bad_paths(Files.patch_paths(String.replace(p, "old.ex", "../x"))) != []
    fd = Path.join([dir, "dev", "topics", "t1", "fix"])
    File.mkdir_p!(fd)
    File.write!(Path.join(fd, "F7.json"), ~s({"id": "bogus"}))
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def x, do: 1\nend\n")
    System.cmd("git", ["init", "-q"], cd: dir)
    File.write!(Path.join(dir, "fix.patch"), File.read!(Path.join(@fixtures, "small.patch")))

    assert {:ok, %{"details" => %{"fix" => "F1"}}} =
             Files.call(ctx, "hub_fix", %{"root_cause" => "x", "diff_path" => "fix.patch"})
  end
end
