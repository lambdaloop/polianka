defmodule Polianka.Root.EdgeCmdsTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.EdgeCmds

  setup do
    repo = Path.join(System.tmp_dir!(), "edgecmds-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(repo, "dev/explore"))
    me = self()

    ctx = %{
      repo: repo,
      session: %{"id" => "n1", "role" => "researcher", "scratch_dir" => "dev/scratch/n1"},
      publish: fn _s, t, p -> send(me, {:pub, t, p}) end,
      send: fn id, txt -> send(me, {:send, id, txt}) end
    }

    on_exit(fn -> File.rm_rf(repo) end)
    {:ok, repo: repo, ctx: ctx}
  end

  defp cmd(op, args), do: %{"op" => op, "actor" => "human", "args" => args}

  test "edit_doc creates, then requires matching base_hash", %{ctx: ctx, repo: repo} do
    assert {:ok, %{"hash" => h}} =
             EdgeCmds.handle("edit_doc", cmd("edit_doc", %{"doc" => "understanding", "text" => "a\n"}), ctx)

    assert File.read!(Path.join(repo, "dev/explore/understanding.md")) == "a\n"
    assert_received {:pub, "doc.edited", _}
    assert_received {:send, "n1", "[polianka.edit_note]" <> _}

    assert {:error, "conflict" <> _} =
             EdgeCmds.handle("edit_doc", cmd("edit_doc", %{"doc" => "understanding", "text" => "b"}), ctx)

    assert {:ok, _} =
             EdgeCmds.handle(
               "edit_doc",
               cmd("edit_doc", %{"doc" => "understanding", "text" => "b", "base_hash" => h}),
               ctx
             )

    assert {:ok, %{"text" => "b"}} = EdgeCmds.handle("doc_get", cmd("doc_get", %{"doc" => "understanding"}), ctx)
  end

  test "edit_doc refuses agents and paths outside dev/", %{ctx: ctx} do
    assert {:error, "human_only"} =
             EdgeCmds.handle(
               "edit_doc",
               %{"actor" => "agent", "args" => %{"doc" => "understanding", "text" => "x"}},
               ctx
             )

    assert {:error, "refused" <> _} =
             EdgeCmds.handle(
               "edit_doc",
               cmd("edit_doc", %{"doc" => "fix_diagnosis", "path" => "../etc/x", "text" => "x"}),
               ctx
             )
  end

  test "revert_commit reverts a commit on HEAD", %{ctx: ctx, repo: repo} do
    g = fn args -> System.cmd("git", ["-C", repo | args], stderr_to_stdout: true) end
    g.(["init", "-q"])
    g.(["config", "user.email", "t@t"])
    g.(["config", "user.name", "t"])
    File.write!(Path.join(repo, "f"), "1")
    g.(["add", "f"])
    g.(["commit", "-qm", "one"])
    File.write!(Path.join(repo, "f"), "2")
    g.(["commit", "-qam", "two"])
    {sha, 0} = g.(["rev-parse", "HEAD"])

    assert {:ok, %{"revert_sha" => _}} =
             EdgeCmds.handle("revert_commit", cmd("revert_commit", %{"sha" => String.trim(sha)}), ctx)

    assert File.read!(Path.join(repo, "f")) == "1"
    assert_received {:pub, "commit.reverted", _}
  end

  test "intent_resolve tells the owner; page trims by since", %{ctx: ctx} do
    assert {:ok, _} =
             EdgeCmds.handle("intent_resolve", cmd("intent_resolve", %{"intent" => "i1", "verdict" => "happened"}), ctx)

    assert_received {:send, "n1", "[polianka] Lili resolved intent i1: happened" <> _}
    assert %{"entries" => [%{"id" => "e2"}], "more" => false} = EdgeCmds.page([%{}, %{}, %{}], "e1", 10_000)
  end

  test "B128: page treats a bad max_bytes as the default and caps a huge one" do
    entries = for i <- 1..3, do: %{"id" => "e#{i}", "text" => String.duplicate("x", 100)}

    for bad <- [nil, "10", -5, 0, 1.5, 10_000_000_000] do
      assert %{"entries" => kept} = EdgeCmds.page(entries, nil, bad)
      assert length(kept) == 3
    end

    assert %{"entries" => [%{"id" => "e3"}], "more" => true} = EdgeCmds.page(entries, nil, 10)
  end
end
