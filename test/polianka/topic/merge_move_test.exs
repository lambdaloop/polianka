defmodule Polianka.Topic.MergeMoveTest do
  @moduledoc """
  Topic merge and folder move executors, run on a throwaway event store (a copy of nothing: never the live core.db).
  """
  use ExUnit.Case, async: false
  alias Polianka.Test.ToolHost
  alias Polianka.Topic
  alias Polianka.Topic.{Merge, Move}
  alias PoliankaWeb.Read

  @moduletag :tmp_dir
  @a "t_merge_a"
  @b "t_merge_b"

  defp post(topic, id, node) do
    %{
      "type" => "post.created",
      "node" => node,
      "takeaway" => "post #{id}",
      "payload" => %{"id" => id, "node" => node, "topic" => topic, "text" => id, "level" => "info"}
    }
  end

  defp posts(topic) do
    {:ok, l} = Read.table(topic, "posts", [])
    l |> Enum.map(& &1["id"]) |> Enum.sort()
  end

  defp topic_row(tid) do
    {:ok, l} = Read.table(tid, "topics", [])
    Enum.find(l, &(&1["id"] == tid))
  end

  describe "merge" do
    setup %{tmp_dir: dir} do
      ToolHost.boot(dir, edge: nil)
      ToolHost.topic(@a, "s_a_root", name: "alpha")
      ToolHost.topic(@b, "s_b_root", name: "beta")
      {:ok, _} = Topic.append(@a, [post(@a, "pa", "s_a_child")])

      {:ok, _} =
        Topic.append(@b, [
          post(@b, "pb1", "s_b_child"),
          post(@b, "pb_mgr", "s_b_root"),
          %{"type" => "watch.registered", "payload" => %{"watch" => %{"id" => "w1"}}},
          post(@b, "pb2", "s_b_child")
        ])

      :ok
    end

    test "copies B's events into A, backs up first, and undo takes them out again", %{tmp_dir: dir} do
      assert {:ok, %{"copied" => 2, "backup" => backup}} = Merge.run(@a, @b, %{actor: "t", via: "test"})
      assert File.exists?(backup)
      assert String.starts_with?(backup, dir) or String.contains?(backup, "topic-ops")

      # B's manager post and its watch stay on B; the two session posts arrive in A with their origin noted
      assert posts(@a) == ["pa", "pb1", "pb2"]
      [copied | _] = Enum.filter(ToolHost.events(@a), &get_in(&1, ["payload", "merged_from", "topic"]))
      assert copied["payload"]["merged_from"]["topic"] == @b
      assert topic_row(@b)["merged_into"] == @a

      # a second run neither copies again nor errors out into a half state
      assert {:error, :already_merged} = Merge.run(@a, @b)

      assert {:ok, _} = Merge.undo(@a, @b, %{actor: "t", via: "test"})
      assert posts(@a) == ["pa"]
      assert topic_row(@b)["merged_into"] in [nil, ""]
      assert {:error, :not_merged} = Merge.undo(@a, @b)
      assert {:error, :already_merged_and_undone} = Merge.run(@a, @b)
      # B itself still has everything: nothing was deleted
      assert "pb1" in posts(@b)
    end

    test "a run that stopped half way resumes without copying twice" do
      [first | _] = Enum.filter(ToolHost.events(@b), &(&1["type"] == "post.created"))
      a_seq = ToolHost.last_seq(@a)

      begun = %{
        "type" => "topic.merged",
        "payload" => %{"topic" => @b, "into" => @a, "phase" => "begun", "a_seq" => a_seq}
      }

      {:ok, _} = Topic.append(@b, [begun])
      copy = post(@a, "pb1", "s_b_child")
      from = %{"topic" => @b, "seq" => first["seq"], "id" => first["id"]}
      {:ok, _} = Topic.append(@a, [put_in(copy, ["payload", "merged_from"], from)])

      assert {:ok, %{"resumed" => true}} = Merge.run(@a, @b)
      ids = for e <- ToolHost.events(@a), e["type"] == "post.created", do: e["payload"]["id"]
      assert Enum.sort(ids) == ["pa", "pb1", "pb2"]
    end

    test "a run interrupted after an imported batch resumes without copying twice" do
      [first, second] = Enum.filter(ToolHost.events(@b), &(&1["type"] == "post.created" and &1["node"] == "s_b_child"))
      a_seq = ToolHost.last_seq(@a)

      begun = %{
        "type" => "topic.merged",
        "payload" => %{"topic" => @b, "into" => @a, "phase" => "begun", "a_seq" => a_seq}
      }

      {:ok, _} = Topic.append(@b, [begun])
      from = %{"topic" => @b, "seq" => first["seq"], "id" => first["id"]}
      {:ok, [_]} = Topic.import(@a, [put_in(post(@a, "pb1", "s_b_child"), ["payload", "merged_from"], from)])

      assert {:ok, %{"resumed" => true, "copied" => 1}} = Merge.run(@a, @b)
      copied = for e <- ToolHost.events(@a), s = get_in(e, ["payload", "merged_from", "seq"]), do: s
      assert Enum.sort(copied) == [first["seq"], second["seq"]]
      assert posts(@a) == ["pa", "pb1", "pb2"]
    end

    test "copied history wakes no manager, runs no dev/ commit and launches no session" do
      start_card = %{
        "type" => "ask.created",
        "node" => "s_b_child",
        "payload" => %{"id" => "a_start", "node" => "s_b_child", "body" => "start?", "access" => %{"op" => "start"}}
      }

      answer = %{"type" => "ask.answered", "payload" => %{"ask" => "a_start", "answer" => %{"option" => "start"}}}
      turn = %{"type" => "turn.ended", "node" => "s_b_child", "payload" => %{"node" => "s_b_child", "turn" => 1}}
      {:ok, _} = Topic.append(@b, [start_card, answer, turn])
      before = ToolHost.last_seq(@a)

      pid = Topic.whereis(@a)
      mfas = [{Polianka.Topic.Effects, :wake_delegated, 2}, {Polianka.Topic.Effects, :dev_touch, 2}]
      mfas = [{Polianka.Tools.Hub, :start_card_followups, 3} | mfas]
      for mfa <- mfas, do: :erlang.trace_pattern(mfa, true, [])
      :erlang.trace(pid, true, [:call])

      try do
        assert {:ok, %{"copied" => 5}} = Merge.run(@a, @b)
        refute_received {:trace, ^pid, :call, _}

        # every event A gained is a copy: nothing was launched or answered on A's side
        new = Enum.filter(ToolHost.events(@a), &(&1["seq"] > before))
        assert new != [] and Enum.all?(new, &get_in(&1, ["payload", "merged_from", "topic"]))

        # control: a live append on A does run the effects
        {:ok, _} = Topic.append(@a, [post(@a, "pa2", "s_a_child")])
        assert_receive {:trace, ^pid, :call, {Polianka.Topic.Effects, :wake_delegated, _}}
      after
        :erlang.trace(pid, false, [:call])
        for mfa <- mfas, do: :erlang.trace_pattern(mfa, false, [])
      end
    end
  end

  describe "merge of a long history" do
    setup %{tmp_dir: dir} do
      ToolHost.boot(dir, edge: nil)
      ToolHost.topic(@a, "s_a_root", name: "alpha")
      ToolHost.topic(@b, "s_b_root", name: "beta")

      {:big, 1200}
      |> Polianka.Parity.events()
      |> Enum.map(fn {t, e} -> Merge.rewrite(e, t, @b) end)
      |> Enum.reject(&String.starts_with?(&1["type"], ["topic.", "watch."]))
      |> Enum.map(&Map.drop(&1, ["topic", "seq"]))
      |> Enum.chunk_every(200)
      |> Enum.each(fn evs -> {:ok, _} = Topic.append(@b, evs) end)

      :ok
    end

    test "the imported projection is the one a full finalize gives, in more than one batch" do
      assert {:ok, %{"copied" => n}} = Merge.run(@a, @b)
      assert n > 500
      st = :sys.get_state(Topic.whereis(@a))

      for t <- ~w(sessions topics topic_ingest asks posts),
          do: assert(Polianka.Topic.TableSync.parity(st.proj, t) == :ok, t)

      assert st.seq == ToolHost.last_seq(@a)
    end
  end

  describe "move" do
    setup %{tmp_dir: dir} do
      ToolHost.boot(dir, edge: nil)
      from = Path.join(dir, "proj")
      File.mkdir_p!(Path.join(from, "dev/worktrees"))
      File.write!(Path.join(from, "note.txt"), "hi")
      ToolHost.topic("t_move", "s_mv_root", name: "mv", folder: from)
      {:ok, from: from, to: Path.join(dir, "moved")}
    end

    test "renames the folder, leaves a link at the old path, and undo puts it back", %{from: from, to: to} do
      assert {:ok, %{"from" => ^from, "to" => ^to}} = Move.run("t_move", from, to, %{actor: "t", via: "test"})
      assert File.read!(Path.join(to, "note.txt")) == "hi"
      assert {:ok, ^to} = File.read_link(from)
      assert topic_row("t_move")["folder"] == to

      assert {:ok, _} = Move.undo("t_move", %{actor: "t", via: "test"})
      assert {:error, :einval} = File.read_link(from)
      assert File.read!(Path.join(from, "note.txt")) == "hi"
      refute File.exists?(to)
      assert topic_row("t_move")["folder"] == from
      assert {:error, :nothing_to_undo} = Move.undo("t_move")
    end

    test "a folder made with Create folder here is created when the move runs", %{from: from, tmp_dir: dir} do
      to = Path.join([dir, "new-parent", "moved"])
      refute File.exists?(Path.dirname(to))
      assert {:ok, %{"to" => ^to}} = Move.run("t_move", from, to, %{actor: "t", via: "test"})
      assert File.read!(Path.join(to, "note.txt")) == "hi"
      assert topic_row("t_move")["folder"] == to
    end

    test "moves into another topic's folder (topics may nest), and undo leaves that topic's folder as it was",
         %{from: from, tmp_dir: dir} do
      other = Path.join(dir, "other")
      File.mkdir_p!(other)
      File.write!(Path.join(other, "theirs.txt"), "keep")
      to = Path.join(other, "proj")
      facts = %{to_kind: :missing, same_device: true, other_folders: [other], sessions: []}
      assert Polianka.Topic.Ops.move_plan(%{"id" => "t_move", "folder" => from}, to, facts)["blockers"] == []

      assert {:ok, %{"to" => ^to}} = Move.run("t_move", from, to, %{actor: "t", via: "test"})
      assert topic_row("t_move")["folder"] == to
      assert File.read!(Path.join(to, "note.txt")) == "hi"

      assert {:ok, _} = Move.undo("t_move", %{actor: "t", via: "test"})
      assert topic_row("t_move")["folder"] == from
      refute File.exists?(to)
      assert File.ls!(other) == ["theirs.txt"] and File.read!(Path.join(other, "theirs.txt")) == "keep"
    end

    test "uses an existing folder another topic shares: nothing on disk moves, and undo points it back",
         %{from: from, tmp_dir: dir} do
      other = Path.join(dir, "other")
      File.mkdir_p!(other)
      File.write!(Path.join(other, "theirs.txt"), "keep")
      facts = %{to_kind: :dir, same_device: true, other_folders: [other], sessions: [%{"status" => "idle"}]}
      plan = Polianka.Topic.Ops.move_plan(%{"id" => "t_move", "folder" => from}, other, facts)
      assert plan["op"] == "use_folder" and plan["blockers"] == []

      assert {:ok, %{"to" => ^other}} = Move.use("t_move", from, other, %{actor: "t", via: "test"})
      assert topic_row("t_move")["folder"] == other
      assert File.read!(Path.join(from, "note.txt")) == "hi"
      assert {:error, :einval} = File.read_link(from)
      assert File.ls!(other) == ["theirs.txt"]

      assert {:ok, _} = Move.undo("t_move", %{actor: "t", via: "test"})
      assert topic_row("t_move")["folder"] == from
      assert File.ls!(other) == ["theirs.txt"] and File.read!(Path.join(from, "note.txt")) == "hi"
      assert {:error, :nothing_to_undo} = Move.undo("t_move")
    end

    test "a failed rename changes nothing", %{from: from} do
      assert {:error, {:rename_failed, _}} = Move.run("t_move", from, "/nonexistent-root-dir/x/y", %{})
      assert File.dir?(from)
      assert topic_row("t_move")["folder"] == from
    end
  end
end
