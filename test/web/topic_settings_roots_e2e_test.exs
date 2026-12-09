defmodule PoliankaWeb.TopicSettingsRootsE2ETest do
  @moduledoc """
  Project roots saved from the topic settings page, end to end through the real components:
  TopicSettingsLive form submit -> the `topic_settings` command (the map `PoliankaWeb.Actions`
  sends) -> the real edge `Runtime` (validates, stores, records the edge projection, publishes
  `topic.settings_changed`) -> the published event applied by the topic server of core ->
  `hub_access_request` inside the root is then allowed at once. Only the core->edge command
  transport (Topic.command / EdgeLink) is bridged by `Bridge`.
  """
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Polianka.Edge.Runtime
  alias Polianka.Test.ToolHost

  @endpoint PoliankaWeb.Endpoint
  @topic "tp_rootse2e"
  @root "s_root"
  @moduletag :tmp_dir

  defmodule Bridge do
    @moduledoc false
    defp cfg, do: :persistent_term.get({__MODULE__, :cfg})

    # PoliankaWeb.Actions.set_project_roots: validate, then the topic_settings command, here delivered to the edge runtime
    def set_project_roots(tid, list, opts) do
      bad = Enum.find(list, &(not (is_map(&1) and match?({:ok, _}, Polianka.ProjectRoots.validate(&1["path"])))))

      if bad do
        {:error, {:bad_arg, "project_roots"}}
      else
        c = %{
          "op" => "topic_settings",
          "topic" => tid,
          "args" => %{"patch" => %{"project_roots" => list}},
          "actor" => "human",
          "via" => "web",
          "idem_key" => opts[:idem_key]
        }

        r = Runtime.handle(cfg().rt, c)
        send(cfg().test, {:edge_reply, r})
        {:ok, "c1"}
      end
    end

    # the page reads the topic row: its settings are what the edge stored
    def topic_settings_row(tid) do
      s = :persistent_term.get({__MODULE__, :settings}, %{})
      {:ok, %{"id" => tid, "name" => "roots", "presence" => "away", "archived" => 0, "settings" => s}}
    end

    def table(_, "grants"), do: {:ok, []}
  end

  setup_all do
    unless Process.whereis(PoliankaWeb.Endpoint) do
      Application.put_env(
        :polianka,
        PoliankaWeb.Endpoint,
        Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
          secret_key_base: String.duplicate("k", 64),
          server: false
        )
      )

      {:ok, pid} = PoliankaWeb.Endpoint.start_link()
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    end

    :ok
  end

  setup %{tmp_dir: dir} do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    old = Application.get_env(:polianka, :data_dir)
    Application.put_env(:polianka, :data_dir, Path.join(dir, "data"))
    Application.put_env(:polianka, :test_web_read, Bridge)
    Application.put_env(:polianka, :test_web_actions, Bridge)

    on_exit(fn ->
      if old, do: Application.put_env(:polianka, :data_dir, old), else: Application.delete_env(:polianka, :data_dir)
      Application.delete_env(:polianka, :test_web_read)
      Application.delete_env(:polianka, :test_web_actions)
      Application.delete_env(:polianka, :test_edge_core)
      :persistent_term.erase({Bridge, :settings})
    end)

    # core: topic server for a topic with no roots yet
    ToolHost.boot(dir)
    me = self()
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    # the topic's own folder is topic-owned (granted at once), so the root under test is another folder
    own = Path.join(dir, "own")
    File.mkdir_p!(own)
    ToolHost.topic(@topic, @root, name: "roots", host: "ws1", folder: own)

    # edge: the real runtime, its publish captured
    rt = :"rt#{System.unique_integer([:positive])}"

    start_supervised!(
      {Runtime,
       [
         name: rt,
         root: Path.join(dir, "edge"),
         edge: "ws1",
         session: __MODULE__,
         start: fn _ -> {:ok, self()} end,
         stop: fn _ -> :ok end,
         publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end
       ]},
      id: rt
    )

    :persistent_term.put({Bridge, :cfg}, %{rt: rt, test: me})
    %{folder: folder, conn: build_conn()}
  end

  setup do: ToolHost.lili_starts()

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")
  defp sid(n), do: "s_" <> String.downcase(req(n))
  defp call(n, tool, args, from), do: ToolHost.call(@topic, n, tool, args, from)
  defp text(r), do: r["text"] || get_in(r, ["result", "text"]) || inspect(r)

  test "a root approved on the settings page is stored and then auto-approves a write request inside it", %{
    folder: folder,
    conn: conn
  } do
    # the kid is a session Lili starts (agent spawns wait for a start card): its access is what is under test
    ToolHost.lili_starts()
    assert call(1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = sid(1)

    # before: no roots, so the request goes to the manager
    assert text(call(2, "hub_access_request", %{"write" => [folder <> "/src/**"], "why" => "w"}, kid)) =~
             "is with your manager"

    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => @topic})
    refute html =~ ~s(class="small root-row">#{folder})

    # an invalid root is refused by the page, nothing reaches the edge
    assert v |> element("#roots-form") |> render_submit(%{"path" => "/tmp"}) =~ "too wide"
    refute_received {:edge_reply, _}

    v |> element("#roots-form") |> render_submit(%{"path" => "  " <> folder <> "  "})

    assert_receive {:edge_reply,
                    %{"settings" => %{"project_roots" => [%{"path" => ^folder, "by" => "human"}]} = stored}}

    # the edge stored it and recorded its projection (edge-side readers: actions, worktrees)
    # (the roots file is written by the settings cache job, a moment after the reply)
    wait_roots = fn wait_roots, n ->
      cond do
        Polianka.ProjectRoots.for_topic(@topic) == [folder] ->
          :ok

        n == 0 ->
          flunk("roots file not written: " <> inspect(Polianka.ProjectRoots.for_topic(@topic)))

        true ->
          Process.sleep(20)
          wait_roots.(wait_roots, n - 1)
      end
    end

    wait_roots.(wait_roots, 100)
    assert_receive {:pub, _, @topic, %{"type" => "topic.settings_changed", "payload" => %{"patch" => patch}} = ev}
    assert patch == %{"project_roots" => stored["project_roots"]}

    # the page shows it once the row carries the stored settings
    :persistent_term.put({Bridge, :settings}, stored)
    assert render(v) =~ folder

    # core applies the edge's event; the next request inside the root is allowed at once
    {:ok, _} = Polianka.Topic.append(@topic, [Map.merge(%{"id" => "ev_set", "ts" => "2024-11-21T00:00:00Z"}, ev)])

    r =
      call(
        3,
        "hub_access_request",
        %{"add" => %{"write" => ["src/**"], "commit" => true}, "why" => "the fix needs edits"},
        kid
      )

    assert r["ok"], inspect(r)
    assert text(r) =~ "Allowed at once"
    id = "a_" <> String.downcase(req(3))

    assert_receive {:pushed,
                    %{
                      "cmd" => %{
                        "op" => "answer_ask",
                        "ask" => ^id,
                        "option" => "allow",
                        "args" => %{"actor" => "auto (project root)"}
                      }
                    }}

    # a broad write is routed to the manager at request time
    assert text(call(4, "hub_access_request", %{"write" => ["/**"], "why" => "w"}, kid)) =~ "is with your manager"
  end

  # Runtime session module (no sessions are started here)
  def info(_), do: %{status: :idle}
end
