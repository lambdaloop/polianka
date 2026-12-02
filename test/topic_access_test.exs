defmodule Polianka.TopicAccessTest do
  use ExUnit.Case, async: true
  alias Polianka.Access.Bounds
  alias Polianka.Broker
  alias Polianka.Broker.{Glue, Grants}
  alias Polianka.TopicAccess

  @moduletag :tmp_dir
  @root "/groups/x/home/y/projects/pi/repo"

  defp grant!(path, topic, access, extra \\ %{}) do
    p =
      Grants.created_payload(
        Map.merge(%{"class" => "access", "topic" => topic, "scope" => %{"access" => access}}, extra)
      )

    Grants.record(path, p)
    p["grant"]
  end

  # known pre-existing failure: merged job_hosts order not stable (passes alone)
  test "merged/adds: per topic, union across grants, revoked ones drop out", %{tmp_dir: d} do
    gp = Path.join(d, "g.json")
    assert TopicAccess.merged("t1", gp) == %{}
    g1 = grant!(gp, "t1", %{"jobs" => true, "network" => "hub-only", "write" => ["/a/**"]})
    grant!(gp, "t1", %{"network" => "on", "commit" => true, "job_hosts" => ["login2: bsub"]})
    grant!(gp, "t2", %{"write" => ["/other/**"]})
    # a grant of another class never counts
    Grants.record(gp, Grants.created_payload(%{"class" => "jobs", "topic" => "t1", "pattern" => "*"}))
    m = TopicAccess.merged("t1", gp)
    assert m["network"] == "on" and m["commit"] == true and m["jobs"] == true
    assert m["write"] == ["/a/**"]
    # the union is what matters; grants come back in map-key order, so compare sorted
    assert Enum.sort(m["job_hosts"]) == ["*", "login2: bsub"]
    assert TopicAccess.merged("t2", gp)["write"] == ["/other/**"]
    Grants.record(gp, Grants.revoked_payload(g1))
    assert TopicAccess.merged("t1", gp)["write"] == []
    refute TopicAccess.merged("t1", gp)["jobs"]
  end

  test "launch access ignores the topic grant: sessions launch with their own bounds only" do
    g = %{
      "jobs" => true,
      "job_hosts" => ["*"],
      "network" => "on",
      "write" => ["/w/**"],
      "data_write" => ["/data/x/**"],
      "commit" => true
    }

    with_g = %{roots: [@root], job_hosts: [], access: g}
    without = %{roots: [@root], job_hosts: []}

    for {declared, mode, role, cwd} <- [
          {%{"write" => ["src/**"]}, "build", "builder", "/wt/a"},
          {%{"network" => "off"}, "research", "researcher", "/wt/b"},
          {%{"write" => false}, "build", "builder", "/wt/c"},
          {%{}, "build", "builder", "/wt"}
        ] do
      assert Bounds.launch_access(declared, mode, role, with_g, nil, cwd) ==
               Bounds.launch_access(declared, mode, role, without, nil, cwd)
    end

    build = Bounds.launch_access(%{"write" => ["src/**"]}, "build", "builder", with_g, nil, "/wt/a")
    refute "/w/**" in List.wrap(build["write"])
    # no job or network reach from the grant; build mode's own commit default is not the grant's
    refute build["jobs"] == true or build["network"] == "on"

    # the manager, root and reviewers are untouched
    for {mode, role} <- [{"manager", "manager"}, {"build", "reviewer"}] do
      declared = %{"write" => ["x/**"]}
      assert Bounds.launch_access(declared, mode, role, with_g) == declared
    end
  end

  describe "broker" do
    defp start(ctx, gp) do
      me = self()
      name = :"ta_broker_#{System.unique_integer([:positive])}"

      opts =
        Glue.broker_opts(
          name: name,
          data_dir: Path.join(ctx.tmp_dir, "data"),
          writable_roots: [ctx.tmp_dir],
          grants: fn sid, topic -> Glue.broker_grants([], sid, topic) end,
          create_grant: fn _sid, _gr -> :ok end,
          emit: fn _, _ -> :ok end,
          deliver: fn sid, r -> send(me, {:delivered, sid, Glue.result_text(r)}) end,
          exec: fn argv, _ ->
            send(me, {:exec, argv})
            %{code: 0}
          end
        )

      {:ok, pid} = Broker.start_link(opts)
      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

      %{
        session_id: "s1",
        topic: "t1",
        outbox: fn _ -> :ok end,
        broker: name,
        grants_path: gp,
        emit: fn type, sid, payload, take -> send(me, {:card, type, sid, payload, take}) end
      }
    end

    defp run(t, ctx, class, argv, extra \\ %{}),
      do:
        Polianka.Tools.call(
          t,
          "hub_run_approved",
          Map.merge(%{"argv" => argv, "cwd" => ctx.tmp_dir, "class" => class, "reason" => "r"}, extra)
        )

    test "a topic jobs grant routes a covered job to the manager's card: it runs only once the manager allows it; irreversible classes still ask",
         ctx do
      gp = Path.join(ctx.tmp_dir, "g.json")
      t = start(ctx, gp)
      # before the grant: the job is outside the topic's bounds, so the manager gets a decline-only card with its reason
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "jobs", ["sbatch", "a.sh"])
      assert_receive {:card, "ask.created", _, %{"irreversible_class" => "jobs"} = p0, _}, 2000
      assert p0["route"] == "manager"
      assert p0["refusal"] =~ "outside the topic's access grant"
      assert Enum.map(p0["options"], & &1["id"]) == ["deny"]

      # with the grant: the card goes to the manager (once or deny) and nothing runs yet
      grant!(gp, "t1", %{"jobs" => true})
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "jobs", ["sbatch", "b.sh"])

      assert_receive {:card, "ask.created", _, %{"route" => "manager", "argv" => ["sbatch", "b.sh"], "id" => id} = p1,
                      _},
                     2000

      assert Enum.map(p1["options"], & &1["id"]) == ["once", "deny"]
      refute_received {:exec, _}

      # the manager's once runs it
      Glue.answer(t.broker, id, "manager", "once")
      assert_receive {:exec, argv}, 2000
      assert List.last(argv) == "b.sh"

      # the manager's deny runs nothing
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "jobs", ["sbatch", "c.sh"])
      assert_receive {:card, "ask.created", _, %{"route" => "manager", "id" => id2}, _}, 2000
      Glue.answer(t.broker, id2, "manager", "deny")
      refute_receive {:exec, _}, 300

      # another topic is not covered: a plain card for Lili
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(%{t | topic: "t2"}, ctx, "jobs", ["sbatch", "d.sh"])
      assert_receive {:card, "ask.created", _, %{"topic" => "t2"} = p2, _}, 2000
      assert p2["route"] == "manager"
      assert p2["refusal"] =~ "outside the topic's access grant"

      # publish, upload and data_delete are never covered by it
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "publish", ["git", "push", "origin", "main"])
      assert_receive {:card, "ask.created", _, %{"irreversible_class" => "publish"}, _}, 2000
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "upload", ["scp", "f", "h.example:/x"])
      assert_receive {:card, "ask.created", _, %{"irreversible_class" => "upload"}, _}, 2000

      assert {:ok, %{"details" => %{"state" => "asked"}}} =
               run(t, ctx, "data_delete", ["rm", "-r", Path.join(ctx.tmp_dir, "x")], %{
                 "paths" => [Path.join(ctx.tmp_dir, "x")]
               })

      assert_receive {:card, "ask.created", _, %{"irreversible_class" => "data_delete"}, _}, 2000
    end

    test "named job hosts only cover their programs", ctx do
      gp = Path.join(ctx.tmp_dir, "g.json")
      t = start(ctx, gp)
      grant!(gp, "t1", %{"job_hosts" => ["login2: bsub"]})
      assert Glue.topic_access_grants("t1", gp) == [%{class: "jobs", pattern: "login2: bsub"}]
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "jobs", ["sbatch", "a.sh"])
    end
  end
end
