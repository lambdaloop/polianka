defmodule Polianka.TopicAccessTest do
  use ExUnit.Case, async: true
  alias Polianka.Access.Bounds
  alias Polianka.Broker
  alias Polianka.Broker.{Glue, Grants}
  alias Polianka.TopicAccess

  @moduletag :tmp_dir
  @root "/groups/x/home/y/projects/pi/repo"

  defp grant!(path, topic, access, extra \\ %{}) do
    p = Grants.created_payload(Map.merge(%{"class" => "access", "topic" => topic, "scope" => %{"access" => access}}, extra))
    Grants.record(path, p)
    p["grant"]
  end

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
    assert m["job_hosts"] == ["*", "login2: bsub"]
    assert TopicAccess.merged("t2", gp)["write"] == ["/other/**"]
    Grants.record(gp, Grants.revoked_payload(g1))
    assert TopicAccess.merged("t1", gp)["write"] == []
    refute TopicAccess.merged("t1", gp)["jobs"]
  end

  test "launch access: network, jobs and hosts reach every non-manager session, writes only full-bounds ones" do
    g = %{"jobs" => true, "job_hosts" => ["*"], "network" => "on", "write" => ["/w/**"], "data_write" => ["/data/x/**"], "commit" => true}
    b = %{roots: [@root], job_hosts: [], access: g}

    build = Bounds.launch_access(%{"write" => ["src/**"]}, "build", "builder", b, nil, "/wt/a")
    assert build["write"] == ["src/**", @root <> "/**", "/w/**"]
    assert build["data_write"] == ["/data/x/**"]
    assert build["commit"] == true and build["network"] == "on" and build["jobs"] == true and build["job_hosts"] == ["*"]

    # research: sandbox stays read-only, but it may reach the network and submit jobs
    r = Bounds.launch_access(%{"network" => "off"}, "research", "researcher", b)
    assert r["network"] == "on" and r["jobs"] == true and r["job_hosts"] == ["*"]
    refute r["write"] && r["write"] != []
    refute r["commit"]

    # a write: false session never gains writes
    ro = Bounds.launch_access(%{"write" => false}, "build", "builder", b)
    assert ro["write"] == false and ro["network"] == "on"

    # the manager, root and reviewers are untouched
    for {mode, role} <- [{"manager", "manager"}, {"build", "reviewer"}] do
      declared = %{"write" => ["x/**"]}
      assert Bounds.launch_access(declared, mode, role, b) == declared
    end

    # an empty topic grant changes nothing
    assert Bounds.launch_access(%{}, "build", "builder", %{roots: [@root], access: %{}}, nil, "/wt") ==
             Bounds.launch_access(%{}, "build", "builder", %{roots: [@root]}, nil, "/wt")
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
          grants: fn sid, topic -> Glue.broker_grants([], sid, topic) ++ Glue.topic_access_grants(topic, gp) end,
          create_grant: fn _sid, _gr -> :ok end,
          emit: fn _, _ -> :ok end,
          deliver: fn sid, r -> send(me, {:delivered, sid, Glue.result_text(r)}) end,
          exec: fn argv, _ -> send(me, {:exec, argv}); %{code: 0} end
        )

      {:ok, pid} = Broker.start_link(opts)
      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

      %{session_id: "s1", topic: "t1", outbox: fn _ -> :ok end, broker: name,
        emit: fn type, sid, payload, take -> send(me, {:card, type, sid, payload, take}) end}
    end

    defp run(t, ctx, class, argv, extra \\ %{}),
      do: Polianka.Tools.call(t, "hub_run_approved", Map.merge(%{"argv" => argv, "cwd" => ctx.tmp_dir, "class" => class, "reason" => "r"}, extra))

    test "a topic jobs grant lets any session of the topic submit with no card; irreversible classes still ask", ctx do
      gp = Path.join(ctx.tmp_dir, "g.json")
      t = start(ctx, gp)
      # before the grant: a card
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "jobs", ["sbatch", "a.sh"])
      assert_receive {:card, "ask.created", _, %{"irreversible_class" => "jobs"}, _}, 2000

      grant!(gp, "t1", %{"jobs" => true})
      assert {:ok, %{"text" => "Covered by a standing grant" <> _}} = run(t, ctx, "jobs", ["sbatch", "b.sh"])
      assert_receive {:exec, argv}, 2000
      assert List.last(argv) == "b.sh"
      refute_received {:card, _, _, _, _}

      # another topic is not covered
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(%{t | topic: "t2"}, ctx, "jobs", ["sbatch", "c.sh"])
      assert_receive {:card, "ask.created", _, %{"topic" => "t2"}, _}, 2000

      # publish, upload and data_delete are never covered by it
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "publish", ["git", "push", "origin", "main"])
      assert_receive {:card, "ask.created", _, %{"irreversible_class" => "publish"}, _}, 2000
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "upload", ["scp", "f", "h.example:/x"])
      assert_receive {:card, "ask.created", _, %{"irreversible_class" => "upload"}, _}, 2000
      assert {:ok, %{"details" => %{"state" => "asked"}}} = run(t, ctx, "data_delete", ["rm", "-r", Path.join(ctx.tmp_dir, "x")], %{"paths" => [Path.join(ctx.tmp_dir, "x")]})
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
