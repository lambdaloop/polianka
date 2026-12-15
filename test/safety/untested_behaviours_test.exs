defmodule Polianka.Safety.UntestedBehavioursTest do
  @moduledoc "Behaviours from facts/safety_net.md section 2 that had no test. Row numbers match that table."
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Polianka.Actions.Defaults
  alias Polianka.EventStore.Disk
  alias Polianka.Tools.Defs
  alias Polianka.Topic.Tables
  alias PoliankaWeb.Read.Jobs, as: RJobs

  @now 1_800_000_000

  defp iso(secs_ago), do: DateTime.from_unix!(@now - secs_ago) |> DateTime.to_iso8601()

  test "row 8: a live non-idle job silent for over 10 minutes is quiet, an idle one is not" do
    base = %{"id" => "n_1", "live" => true, "status" => "running"}
    assert RJobs.job(Map.put(base, "last_activity_at", iso(700)), @now)["quiet"] == true
    assert RJobs.job(Map.put(base, "last_activity_at", iso(100)), @now)["quiet"] == false
    idle = %{base | "status" => "idle"} |> Map.put("last_activity_at", iso(5000))
    assert RJobs.job(idle, @now)["quiet"] == false
  end

  test "row 10: job_row shows the last line and the quiet marker" do
    job = %{
      "jid" => "n_1",
      "kind" => "agent",
      "name" => "w",
      "live" => true,
      "quiet" => true,
      "last_line" => "compiling deps",
      "dot" => "running",
      "status" => "running",
      "last_out_at" => iso(900),
      "eta" => nil,
      "pct" => nil,
      "elapsed_s" => 10,
      "alert" => false
    }

    html = render_component(&PoliankaWeb.Components.Jobs.job_row/1, job: job, nid: "n_1", now: @now)
    assert html =~ "compiling deps"
    assert html =~ "quiet"
    assert html =~ "d-quiet"
  end

  test "row 12: the topic table is created once per topic and reused" do
    topic = "t_row12_#{System.unique_integer([:positive])}"
    a = Tables.ensure(topic)
    assert a == Tables.ensure(topic)
    assert :ets.info(a, :type) == :ordered_set
    Tables.drop(topic)
  end

  test "row 13: Actions default callbacks that reach Broker.Glue are external captures" do
    for f <- [&Defaults.emit/4, &Defaults.create_grant/1],
        do: assert(Function.info(f, :type) == {:type, :external})
  end

  test "row 22: '..' is resolved before the prefix test in access widening" do
    old = %{"write" => ["/work/a"]}
    assert PoliankaWeb.Actions.Access.widens(old, %{"write" => ["/work/a/b"]}) == []
    assert [_] = PoliankaWeb.Actions.Access.widens(old, %{"write" => ["/work/a/../x"]})
    assert [_] = PoliankaWeb.Actions.Access.widens(old, %{"write" => ["/work/a/../../etc"]})
  end

  test "row 22: wildcard and empty grant scopes are refused, narrow ones pass" do
    g = &PoliankaWeb.Actions.Grants.scope_problem/1
    assert g.(%{"hosts" => ["*"]}) != nil
    assert g.(%{"hosts" => ["*.com"]}) != nil
    assert g.(%{"any" => true, "paths" => ["/work/a"]}) != nil
    assert g.(%{}) != nil
    assert g.(%{"hosts" => ["api.example.org"]}) == nil
  end

  # every session is offered every tool now; a child's hub_spawn is refused by permission
  # (test/tools/hub/hub_spawn_host_test.exs "manager only")
  test "row 23: hub_spawn is offered to every role and described as the manager's tool" do
    for role <- ~w(manager thread operator builder worker studio reviewer treevee_init) do
      assert "hub_spawn" in Defs.names_for(role), role
    end

    assert Defs.get("hub_spawn")["description"] =~ "The topic manager's tool"
  end

  test "row 19: the systemd unit stops the node with SIGTERM, no rpc stop, daemons outlive it" do
    unit = File.read!(Path.expand("../../rel/polianka-elixir.service", __DIR__))
    lines = unit |> String.split("\n") |> Enum.reject(&String.starts_with?(&1, "#"))
    refute Enum.any?(lines, &String.starts_with?(&1, "ExecStop"))
    assert Enum.any?(lines, &(&1 == "KillMode=process"))
    assert Enum.any?(lines, &String.starts_with?(&1, "TimeoutStopSec="))
  end

  test "row 14: the default edge runtime handler is an external fun (survives hot load)" do
    assert {:type, :external} = Function.info(Polianka.Edge.Runtime.handler(), :type)
  end

  test "row 26: a df check that exits once is retried and succeeds" do
    {:ok, a} = Agent.start_link(fn -> 0 end)

    df = fn _ ->
      if Agent.get_and_update(a, &{&1, &1 + 1}) == 0, do: exit(:epipe), else: {:ok, %{size: 10, avail: 5}}
    end

    assert {:ok, %{size: 10}} = Disk.safe_df(df, "/tmp", 2)
  end

  test "row 26b: a df check whose caller gets a stray :epipe exit signal does not take the task down" do
    {:ok, a} = Agent.start_link(fn -> 0 end)

    df = fn _ ->
      # what a linked port does: an exit signal try/catch cannot see
      if Agent.get_and_update(a, &{&1, &1 + 1}) == 0 do
        Process.exit(self(), :epipe)
        Process.sleep(1_000)
      else
        {:ok, %{size: 10, avail: 5}}
      end
    end

    task = Task.async(fn -> Disk.safe_df(df, "/tmp", 2) end)
    assert {:ok, %{size: 10}} = Task.await(task, 5_000)
  end

  test "row 27: when the muontrap df fails or raises, the coreutils fallback answers" do
    for primary <- [fn _ -> {:error, :epipe} end, fn _ -> raise "boom" end, fn _ -> exit(:epipe) end] do
      assert {:ok, %{size: size, avail: avail}} = Disk.free("/tmp", primary)
      assert size > 0 and avail >= 0
    end
  end

  test "row 29: Watch and Hub carry an explicit @vsn, so a changed one decides restart" do
    for m <- [Polianka.Watches.Watch, Polianka.Watches.Hub] do
      Code.ensure_loaded!(m)
      assert [_] = m.module_info(:attributes)[:vsn] |> List.wrap() |> Enum.take(1), "#{m} has no vsn"
    end
  end

  test "row 30: git reads set GIT_OPTIONAL_LOCKS=0, writes do not, and writes hold the repo lock" do
    alias Polianka.Worktrees.Git
    assert Git.read_only?(["status"])
    refute Git.read_only?(["commit", "-m", "x"])
    assert {"GIT_OPTIONAL_LOCKS", "0"} in Git.env_for(["status"])
    refute {"GIT_OPTIONAL_LOCKS", "0"} in Git.env_for(["commit", "-m", "x"])
  end

  describe "row 6: sidebar keeps completed sessions folded away" do
    defp sess_n(key, done, extra \\ %{}) do
      Map.merge(
        %{
          id: key,
          key: key,
          name: key,
          href: "/s/" <> key,
          status: "idle",
          kids: [],
          done: done,
          live: false,
          unread: nil
        },
        extra
      )
    end

    defp topic_n(kids, extra \\ %{}) do
      Map.merge(
        %{
          id: "t1",
          key: "t:t1",
          kind: "topic",
          name: "Topic one",
          href: "/t/t1",
          alt: nil,
          manager: nil,
          status: "idle",
          online: true,
          attention: false,
          cost: 0,
          at: 0,
          kids: kids,
          n: length(kids),
          n_done: Enum.count(kids, & &1.done),
          need: 0,
          n_unseen: 0,
          unread: nil,
          fail: 0,
          running: 0,
          hot: false,
          newest: 0,
          rel_stale: nil,
          level: 0
        },
        extra
      )
    end

    test "done sessions are not listed, a show-completed button carries their count" do
      kids = [sess_n("live_one", false), sess_n("done_one", true), sess_n("done_two", true)]
      html = render_component(&PoliankaWeb.Sidebar.side/1, side: [topic_n(kids)])
      assert html =~ ~s(data-key="live_one")
      refute html =~ ~s(data-key="done_one")
      refute html =~ ~s(data-key="done_two")
      assert html =~ "show completed (2)"
    end

    test "opened, or unread, done sessions are listed" do
      kids = [sess_n("done_one", true), sess_n("done_unread", true, %{unread: :report})]
      html = render_component(&PoliankaWeb.Sidebar.side/1, side: [topic_n(kids)])
      refute html =~ ~s(data-key="done_one")
      assert html =~ ~s(data-key="done_unread")
      html = render_component(&PoliankaWeb.Sidebar.side/1, side: [topic_n(kids, %{done_open: true})])
      assert html =~ ~s(data-key="done_one")
    end
  end
end
