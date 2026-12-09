defmodule Polianka.Tools.Hub.TopicOwnedTest do
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.Projection
  alias Polianka.Projection.Db
  alias Polianka.Test.ToolHost
  alias Polianka.Tools.Hub.TopicOwned

  @moduletag :tmp_dir
  @topic "tp_owned"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    folder = Path.join(dir, "proj")
    File.mkdir_p!(folder)
    # no project roots at all: the topic's own folder is its record
    ToolHost.topic(@topic, @root, name: "owned", host: "ws1", folder: folder)
    %{folder: folder}
  end

  defp text(r), do: r["text"] || get_in(r, ["result", "text"]) || inspect(r)

  defp kid do
    assert ToolHost.call(@topic, 1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    "s_" <> String.downcase(ToolHost.req(1))
  end

  defp request(n, add, sid),
    do: ToolHost.call(@topic, n, "hub_access_request", %{"add" => add, "why" => "the task needs it"}, sid)

  test "a write and a data_write inside the topic folder are granted at once, with an audit row", %{folder: folder} do
    sid = kid()
    r = request(2, %{"write" => ["src/**"], "data_write" => [folder <> "/data/**"]}, sid)
    assert r["ok"], inspect(r)
    assert text(r) =~ "Allowed at once"
    id = "a_" <> String.downcase(ToolHost.req(2))

    assert_receive {:pushed,
                    %{
                      "cmd" => %{
                        "op" => "answer_ask",
                        "ask" => ^id,
                        "option" => "allow",
                        "args" => %{"via" => "project_root"}
                      }
                    }}

    ev = Enum.find(ToolHost.events(@topic), &(&1["type"] == "approval.delegated"))
    assert ev["payload"]["ask"] == id and ev["payload"]["bounds"] =~ "topic's own record"
  end

  test "outside the record goes to the manager, a broad write too, no auto answer", %{folder: folder} do
    sid = kid()
    assert text(request(2, %{"write" => ["/elsewhere/x/**"]}, sid)) =~ "is with your manager"
    assert text(request(3, %{"data_write" => ["/elsewhere/data/**"]}, sid)) =~ "is with your manager"
    assert text(request(4, %{"write" => [folder <> "/**", "/**"]}, sid)) =~ "is with your manager"
    refute_receive {:pushed, %{"cmd" => %{"op" => "answer_ask"}}}, 50
  end

  test "a write or credential request never makes a card for Lili, even in human_all" do
    Polianka.ApprovalMode.record(@topic, "human_all")
    sid = kid()
    assert text(request(2, %{"write" => ["/elsewhere/x/**"]}, sid)) =~ "is with your manager"
    assert text(request(3, %{"credential" => "ssh"}, sid)) =~ "is with your manager"
    asks = ToolHost.events(@topic) |> Enum.filter(&(&1["type"] == "ask.created"))
    assert length(asks) == 2
    assert Enum.all?(asks, &(&1["payload"]["access"]["route"] == "manager")), inspect(asks)
  end

  describe "routine/5" do
    defp ctx(grants) do
      proj = Enum.reduce(grants, Projection.new(), &Db.replace(&2, "grants", &1))
      %{proj: proj, topic: @topic}
    end

    defp grant(id, access),
      do: %{
        "id" => id,
        "grant_id" => id,
        "topic" => @topic,
        "d12_class" => "access",
        "state" => "open",
        "scope" => %{"access" => access}
      }

    test "a folder of a recorded topic grant is part of the record", %{folder: folder} do
      ctx = ctx([grant("g1", %{"write" => ["/srv/lab/shared/**"], "data_write" => ["/srv/lab/data/**"]})])
      add = %{"write" => ["/srv/lab/shared/x/**"], "data_write" => ["/srv/lab/data/run1/**"]}
      assert {:ok, why} = TopicOwned.routine(add, ctx, [], folder)
      assert why =~ "/srv/lab/shared"
      assert {:error, _} = TopicOwned.routine(%{"write" => ["/srv/lab/other/**"]}, ctx, [], folder)
      assert {:error, _} = TopicOwned.routine(%{"data_write" => ["/srv/lab/other/**"]}, ctx, [], folder)
    end

    test "a closed grant, network and jobs are not the record", %{folder: folder} do
      closed = put_in(grant("g1", %{"write" => ["/srv/lab/shared/**"]}), ["state"], "revoked")
      assert {:error, _} = TopicOwned.routine(%{"write" => ["/srv/lab/shared/x/**"]}, ctx([closed]), [], folder)
      assert {:error, _} = TopicOwned.routine(%{"write" => [folder <> "/a/**"], "network" => "on"}, ctx([]), [], folder)
      assert {:error, _} = TopicOwned.routine(%{"write" => [folder <> "/a/**"], "jobs" => true}, ctx([]), [], folder)
    end

    test "hub data is never inside the record, even under a grant", %{folder: folder} do
      data = Polianka.Config.get(:data_dir)
      ctx = ctx([grant("g1", %{"write" => [data <> "/**"]})])
      assert {:error, why} = TopicOwned.routine(%{"write" => [data <> "/core.db"]}, ctx, [data], folder)
      assert why =~ "hub data"
    end
  end
end
