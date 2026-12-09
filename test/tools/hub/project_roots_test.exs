defmodule Polianka.Tools.Hub.ProjectRootsTest do
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.Projection.Db
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_roots"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    roots = [%{"path" => folder, "by" => "human", "at" => "2024-11-20T00:00:00Z"}]
    ToolHost.topic(@topic, @root, name: "roots", host: "ws1", folder: folder, settings: %{"project_roots" => roots})
    %{h: @topic, folder: folder}
  end

  defp req(n), do: ToolHost.req(n)
  defp sid(n), do: "s_" <> String.downcase(req(n))

  defp call(h, n, tool, args, from), do: ToolHost.call(h, n, tool, args, from)

  defp text(r), do: r["text"] || get_in(r, ["result", "text"]) || inspect(r)

  defp spawn_kid(h, n) do
    assert call(h, n, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    sid(n)
  end

  defp inject(h, type, payload, node) do
    ev = %{
      "id" => "ev_#{System.unique_integer([:positive])}",
      "type" => type,
      "node" => node,
      "ts" => "2024-11-21T00:00:00Z",
      "payload" => payload
    }

    {:ok, _} = Polianka.Topic.append(h, [ev])
  end

  defp events, do: ToolHost.events(@topic)

  test "a write request inside an approved root is allowed at once, card-less, by auto (project root)", %{h: h} do
    kid = spawn_kid(h, 1)

    r =
      call(
        h,
        2,
        "hub_access_request",
        %{"add" => %{"write" => ["src/**"], "commit" => true}, "why" => "the fix needs edits"},
        kid
      )

    assert r["ok"], inspect(r)
    assert text(r) =~ "Allowed at once"
    id = "a_" <> String.downcase(req(2))

    assert_receive {:pushed,
                    %{
                      "cmd" => %{
                        "op" => "answer_ask",
                        "ask" => ^id,
                        "option" => "allow",
                        "args" => %{"actor" => "auto (project root)"} = args
                      }
                    }}

    # the edge routes the allow to its access handler only with the ask record (proposed access)
    assert args["via"] == "project_root"
    assert args["ask_record"]["id"] == id and args["ask_record"]["irreversible_class"] == "access"

    assert args["ask_record"]["access"]["op"] == "request" and
             "src/**" in args["ask_record"]["access"]["proposed"]["write"]

    refute Map.has_key?(r["details"] || %{}, "ask_record")
    ev = Enum.find(events(), &(&1["type"] == "approval.delegated"))
    assert ev["payload"]["by"] == "auto (project root)"
    assert ev["payload"]["ask"] == id
  end

  test "a request that is already covered names what it asked for in the reply", %{h: h} do
    kid = spawn_kid(h, 1)
    r = call(h, 2, "hub_access_request", %{"network" => "on", "why" => "w"}, kid)
    assert text(r) =~ "Already allowed, nothing to request: " and not (text(r) =~ "request: .")
  end

  test "outside the root, network and data areas go to the manager, not Lili's card", %{h: h} do
    kid = spawn_kid(h, 1)

    assert text(call(h, 2, "hub_access_request", %{"write" => ["/elsewhere/x/**"], "why" => "w"}, kid)) =~
             "is with your manager"

    # a broad write is routed to the manager like any other access request
    assert text(call(h, 4, "hub_access_request", %{"write" => ["/**"], "why" => "w"}, kid)) =~ "is with your manager"

    assert text(call(h, 3, "hub_access_request", %{"write" => ["src/**"], "network" => "on", "why" => "w"}, kid)) =~
             "is with your manager"

    refute_receive {:pushed, %{"cmd" => %{"op" => "answer_ask"}}}, 50
  end

  test "hub_approve answers a routine start card inside the roots without a delegation; irreversible stays Lili's", %{
    h: h,
    folder: folder
  } do
    kid = spawn_kid(h, 1)

    start = fn id, prop ->
      inject(
        h,
        "ask.created",
        %{
          "id" => id,
          "node" => kid,
          "session" => kid,
          "irreversible_class" => "access",
          "status" => "open",
          "access" => %{"op" => "start", "session" => kid, "proposed" => prop},
          "options" => [%{"id" => "start"}, %{"id" => "cancel"}],
          "takeaway" => "start?"
        },
        kid
      )
    end

    start.("ask_s", %{"write" => [folder <> "/**"], "network" => "off"})
    r = call(h, 2, "hub_approve", %{"ask" => "ask_s", "option" => "start"}, @root)
    assert r["ok"], inspect(r)
    assert text(r) =~ "inside the approved project roots"
    assert_receive {:pushed, %{"cmd" => %{"op" => "answer_ask", "ask" => "ask_s", "option" => "start"}}}
    start.("ask_n", %{"write" => [folder <> "/**"], "network" => "on"})
    r = call(h, 3, "hub_approve", %{"ask" => "ask_n", "option" => "start"}, @root)
    refute r["ok"]
    assert text(r) =~ "outside the project roots"

    inject(
      h,
      "ask.created",
      %{
        "id" => "ask_u",
        "node" => kid,
        "session" => kid,
        "irreversible_class" => "upload",
        "gate" => %{"fingerprint" => "f"}
      },
      kid
    )

    r = call(h, 4, "hub_approve", %{"ask" => "ask_u", "option" => "approve"}, @root)
    refute r["ok"]
    assert text(r) =~ "no delegation is active"
    assert Db.get(ToolHost.projection(h), "asks", "ask_u")
  end

  test "a build spawn Lili asked for, writing inside the root, launches at once (no Start card)", %{h: h} do
    r =
      call(
        h,
        1,
        "hub_spawn",
        %{
          "task" => "fix the crate",
          "name" => "wake",
          "mode" => "build",
          "access" => %{"write" => ["crates/**", "tests/**"], "commit" => true}
        },
        @root
      )

    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    refute Enum.any?(Polianka.Projection.rows(ToolHost.projection(h), "asks"), &(&1["status"] == "open"))
  end

  test "with commit, the root's .git is inside: a request for it is allowed at once", %{h: h, folder: folder} do
    kid = spawn_kid(h, 1)

    r =
      call(
        h,
        2,
        "hub_access_request",
        %{"add" => %{"write" => [folder <> "/.git/**"], "commit" => true}, "why" => "commit"},
        kid
      )

    assert text(r) =~ "Allowed at once", inspect(r)
  end

  test "a card the manager approves is no longer open for Lili", %{h: h, folder: folder} do
    kid = spawn_kid(h, 1)

    inject(
      h,
      "ask.created",
      %{
        "id" => "ask_m",
        "node" => kid,
        "session" => kid,
        "irreversible_class" => "access",
        "status" => "open",
        "access" => %{
          "op" => "start",
          "session" => kid,
          "proposed" => %{"write" => [folder <> "/**"], "network" => "off"}
        },
        "options" => [%{"id" => "start"}, %{"id" => "cancel"}],
        "takeaway" => "start?"
      },
      kid
    )

    r = call(h, 2, "hub_approve", %{"ask" => "ask_m", "option" => "start"}, @root)
    assert r["ok"], inspect(r)
    d = Enum.filter(events(), &(&1["type"] == "approval.delegated"))
    assert [_] = d
    assert Db.get(ToolHost.projection(h), "asks", "ask_m")["status"] == "answered"
  end

  test "B034: an agent's network start waits on the card; only Lili's Start on the card launches", %{
    h: h,
    folder: folder
  } do
    access = %{"write" => [Path.join(folder, "src/**")], "network" => "on", "commit" => true}

    r =
      ToolHost.call(
        h,
        30,
        "hub_spawn",
        %{
          "task" => "download and fetch http",
          "brief" => "fetch it",
          "name" => "n1",
          "role" => "reviewer",
          "access" => access
        },
        @root,
        %{"actor" => "agent", "start_card" => false}
      )

    assert r["details"]["access_pending"] == true, inspect(r)
    refute_received {:pushed, %{"cmd" => %{"op" => "spawn"}}}

    last = %{"text" => "please download the dataset", "at" => 1}

    r2 =
      ToolHost.call(
        h,
        31,
        "hub_spawn",
        %{"task" => "get it", "name" => "n2", "role" => "reviewer", "access" => access},
        @root,
        %{
          "actor" => "human",
          "start_card" => true,
          "last_human" => last
        }
      )

    assert r2["details"]["launch"] == true, inspect(r2)
  end
end
