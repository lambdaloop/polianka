defmodule Polianka.FewerAsksTest do
  # only irreversible asks reach Lili: rooted starts, commit/.git and worktrees, delegated answers
  # leave her open cards, registry hosts by default
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub.Starts
  alias Polianka.ProjectRoots
  alias Polianka.Projection
  alias Polianka.Projection.Db

  @pi "/groups/lab/home/u/projects/pi"
  @jcode @pi <> "/jcode"

  describe "rule 1: starts inside project roots need no Start card" do
    test "swarm-wake-idle shape: writes jcode/crates/**, jcode/tests/** from the topic folder above the root" do
      acc = %{"write" => ["jcode/crates/**", "jcode/tests/**"], "commit" => true, "network" => "on"}
      assert {:ok, "project_root"} = Starts.without_card(acc, "build", nil, nil, %{root: @pi, project_roots: [@jcode]})
    end

    test "same with the topic folder being the root (relative crates/**, tests/**)" do
      acc = %{"write" => ["crates/**", "tests/**"], "network" => "off"}
      assert {:ok, _} = Starts.without_card(acc, "build", nil, nil, %{root: @jcode, project_roots: [@jcode]})
    end

    test "a research start writing inside the roots starts too (writes inside roots are routine)" do
      acc = %{"write" => ["jcode/src/**"]}

      assert {:ok, "project_root"} =
               Starts.without_card(acc, "research", nil, nil, %{root: @pi, project_roots: [@jcode]})
    end

    test "outside the roots, data areas and jobs still get a card" do
      o = %{root: @pi, project_roots: [@jcode]}
      assert {:card, _} = Starts.without_card(%{"write" => ["/etc/x/**"]}, "build", nil, nil, o)

      assert {:card, _} =
               Starts.without_card(%{"write" => ["jcode/**"], "data_write" => ["/data/x"]}, "build", nil, nil, o)

      assert {:card, _} =
               Starts.without_card(
                 %{"write" => ["jcode/**"], "jobs" => true, "job_hosts" => ["h"]},
                 "build",
                 nil,
                 nil,
                 o
               )
    end

    test "network wider than the mode template still needs the task to ask for it" do
      o = %{root: @pi, project_roots: [@jcode]}
      assert {:card, _} = Starts.without_card(%{"write" => ["jcode/x/**"], "network" => "on"}, "studio", nil, nil, o)

      assert {:ok, _} =
               Starts.without_card(
                 %{"write" => ["jcode/x/**"], "network" => "on"},
                 "studio",
                 nil,
                 nil,
                 Map.put(o, :task_wants_network, true)
               )
    end

    test "auto-approve off for the topic is respected" do
      assert {:card, _} =
               Starts.without_card(%{"write" => ["jcode/x/**"]}, "build", nil, nil, %{
                 root: @pi,
                 project_roots: [@jcode],
                 auto_approve: false
               })
    end

    test "in-template, network-free, jobs-free starts still start without roots" do
      assert {:ok, "auto_approve_start"} =
               Starts.without_card(%{"write" => ["src/**"], "network" => "off"}, "build", nil, nil, %{root: @jcode})
    end
  end

  describe "rule 2: commit makes .git and worktree dirs count as inside" do
    test "a root's .git only with commit" do
      assert {:ok, _} =
               Starts.without_card(
                 %{"write" => [@jcode <> "/.git/**", "jcode/src/**"], "commit" => true},
                 "build",
                 nil,
                 nil,
                 %{root: @pi, project_roots: [@jcode]}
               )

      assert {:error, why} = ProjectRoots.routine_add(%{"write" => [@jcode <> "/.git/**"]}, [@jcode], @pi)
      assert why =~ "git internals need commit"
      assert {:ok, _} = ProjectRoots.routine_add(%{"write" => [@jcode <> "/.git/**"]}, [@jcode], @pi, commit: true)
      assert {:ok, _} = ProjectRoots.routine_add(%{"write" => [@jcode <> "/.git/**"], "commit" => true}, [@jcode], @pi)
    end

    test "worktree dirs: <root>/dev/worktrees and the topic's dev/worktrees; the old var/worktrees layout is not routine" do
      assert {:ok, _} = ProjectRoots.routine_add(%{"write" => [@jcode <> "/dev/worktrees/w1/**"]}, [@jcode], @pi)

      assert {:ok, "inside the topic's worktree dirs"} =
               ProjectRoots.routine_add(%{"write" => ["dev/worktrees/s_1/**"], "commit" => true}, [], @pi)

      assert {:error, _} = ProjectRoots.routine_add(%{"write" => ["var/worktrees/s_1/**"], "commit" => true}, [], @pi)
      assert {:ok, _} = ProjectRoots.routine_add(%{"write" => ["dev/worktrees/w/**"]}, [], @pi)
      assert {:error, _} = ProjectRoots.routine_add(%{"write" => ["src/**"]}, [], @pi)

      assert {:ok, "project_root"} =
               Starts.without_card(%{"write" => ["dev/worktrees/s_9/**"], "commit" => true}, "build", nil, nil, %{
                 root: @pi,
                 project_roots: []
               })
    end

    test "the template route (no roots): with commit, the checkout's .git is no longer protected" do
      assert {true, []} = Starts.routine(%{"write" => [".git/**", "src/**"], "commit" => true}, "build", nil, @jcode)
      assert {false, [r]} = Starts.routine(%{"write" => [".git/**"]}, "build", nil, @jcode)
      assert r =~ "protected"
    end
  end

  describe "rule 3: answered cards leave Lili's view" do
    defp apply_ev(st, type, payload, n) do
      at = "2026-11-23T00:00:0#{n}Z"

      Projection.apply(st, %{
        "id" => "e#{n}",
        "seq" => n,
        "rowid" => n,
        "topic" => "t",
        "node" => "s1",
        "ts" => at,
        "received_at" => at,
        "type" => type,
        "payload" => payload
      })
    end

    test "approval.delegated (manager or project root) closes the open ask at once" do
      st =
        Projection.new()
        |> apply_ev(
          "ask.created",
          %{
            "id" => "a_1",
            "node" => "s1",
            "session" => "s1",
            "status" => "open",
            "irreversible_class" => "access",
            "options" => [%{"id" => "allow"}],
            "takeaway" => "more access?"
          },
          1
        )

      assert Db.get(st, "asks", "a_1")["status"] == "open"

      st =
        apply_ev(
          st,
          "approval.delegated",
          %{"ask" => "a_1", "option" => "allow", "actor" => "manager", "what" => "approved"},
          2
        )

      a = Db.get(st, "asks", "a_1")
      assert a["status"] == "answered"
      assert a["answer"]["pending"] == true
      # the edge's ask.answered later overwrites the pending marker
      st = apply_ev(st, "ask.answered", %{"ask" => "a_1", "answer" => %{"option" => "allow"}}, 3)
      refute Db.get(st, "asks", "a_1")["answer"]["pending"]
    end

    test "a delegated record never reopens or rewrites a closed ask" do
      st =
        Projection.new()
        |> apply_ev("ask.created", %{"id" => "a_2", "node" => "s1", "status" => "open", "takeaway" => "q"}, 1)
        |> apply_ev("ask.cancelled", %{"ask" => "a_2", "reason" => "x"}, 2)
        |> apply_ev("approval.delegated", %{"ask" => "a_2", "option" => "allow", "actor" => "manager"}, 3)

      assert Db.get(st, "asks", "a_2")["status"] == "cancelled"
    end
  end

  describe "rule 4: package registries are default egress hosts" do
    test "every registry host is allowed by the default policy" do
      p = Polianka.Egress.Policy.new(%{})

      for h <- Polianka.Egress.Policy.registry_hosts(),
          do: assert(Polianka.Egress.Policy.decide(p, h, 443) == :allow, h)

      assert "repo.hex.pm" in Polianka.Egress.Policy.registry_hosts()
      assert Polianka.Egress.Policy.decide(p, "upload.example.com", 443) == :deny
    end
  end
end
