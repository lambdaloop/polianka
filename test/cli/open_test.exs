defmodule Polianka.CLI.OpenTest do
  use ExUnit.Case, async: false
  alias Polianka.CLI
  alias Polianka.CLI.Open

  defmodule Api do
    def put(k, v), do: :persistent_term.put({__MODULE__, k}, v)
    def get(k, d \\ nil), do: :persistent_term.get({__MODULE__, k}, d)
    def sessions, do: get(:sessions, [])

    def handle(c),
      do:
        (
          put(:handled, [c | get(:handled, [])])
          get(:reply, %{"accepted" => true})
        )

    def info(sid), do: get({:info, sid})
    def topic_name(t), do: get({:tname, t})

    def create(name, kw) do
      put(:created, {name, kw})
      sid = "s_new"

      put(:sessions, [
        %{
          "id" => sid,
          "topic" => name <> "-abc123",
          "role" => "manager",
          "status" => "starting",
          "cwd" => kw[:cwd],
          "slug" => kw[:slug]
        }
      ])

      put({:info, sid}, %{id: sid, home: "/edge/home", run: "/edge/run", jsid: "session_new"})
      {:ok, %{topic: name <> "-abc123", manager: sid}}
    end
  end

  setup do
    for k <- [:sessions, :handled, :created, :reply], do: :persistent_term.erase({Api, k})
    tmp = Path.join(System.tmp_dir!(), "open-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    %{tmp: tmp, opts: [api: Api, state_dir: Path.join(tmp, "state"), host: "edge1", wait_ms: 0]}
  end

  test "open a paused manager: home/run/jsid from info, manager resumed", %{tmp: tmp, opts: opts} do
    folder = Path.join(tmp, "proj")
    home = Path.join(tmp, "home")

    Api.put(:sessions, [
      %{
        "id" => "s_mgr",
        "topic" => "t_abc",
        "slug" => "proj",
        "role" => "manager",
        "status" => "paused",
        "home" => home,
        "run" => "/tmp/pe-run/abc",
        "cwd" => folder
      }
    ])

    Api.put({:info, "s_mgr"}, %{id: "s_mgr", home: home, run: "/tmp/pe-run/abc", jsid: "session_live"})

    assert {:ok, r} = Open.resolve("proj", folder, opts)
    assert %{home: ^home, run: "/tmp/pe-run/abc", jsid: "session_live", manager: "s_mgr", created: false} = r
    assert [%{"op" => "resume", "session" => "s_mgr"}, %{"op" => "topic_attach"}] = Api.get(:handled)

    assert {:exec, argv} = Open.run("proj", folder, %{}, opts)

    assert argv == [
             "env",
             "JCODE_HOME=" <> home,
             "POLIANKA_JCODE_MANAGER_TOPIC=proj",
             "POLIANKA_TOPIC_NAME=proj",
             "JCODE_SESSION_LABEL=proj",
             "JCODE_EXTERNAL_SERVER=1",
             "jcode",
             "--no-update",
             "--socket",
             "/tmp/pe-run/abc/jcode.sock",
             "--resume",
             "session_live"
           ]
  end

  test "closing a topic asks the edge to close it now and says what stopped", %{tmp: tmp, opts: opts} do
    Api.put(:sessions, [
      %{"id" => "s_mgr", "topic" => "t_abc", "slug" => "proj", "role" => "manager", "status" => "idle", "cwd" => tmp}
    ])

    Api.put(:reply, %{"accepted" => true, "closed" => ["s_mgr", "s_kid"], "left_procs" => 0})
    assert {:print, text} = Open.close("proj", tmp, opts)
    assert text =~ "closed topic proj: 2 session(s) stopped"
    assert text =~ "resume them on the current jcode build"
    assert [%{"op" => "close_topic", "topic" => "t_abc", "now" => true, "actor" => "lili"}] = Api.get(:handled)

    Api.put(:reply, %{"accepted" => true, "closed" => ["s_mgr"], "left_procs" => 2})
    assert {:print, left} = Open.close("proj", tmp, opts)
    assert left =~ "2 process(es) still running"
    Api.put(:reply, %{"accepted" => true, "closed" => []})
    assert {:print, none} = Open.close("proj", tmp, opts)
    assert none =~ "no live session"
    assert {:error, msg} = Open.close("nope", "/elsewhere", opts)
    assert msg =~ "no topic"
  end

  test "B224: a topic without a valid slug is opened, closed and attached by its topic id", %{tmp: tmp, opts: opts} do
    Api.put(:sessions, [
      %{
        "id" => "s_mgr",
        "topic" => "t_01ABCDEF",
        "slug" => "My Topic",
        "role" => "manager",
        "status" => "idle",
        "cwd" => tmp
      }
    ])

    r = %{home: "/h", run: "/r", jsid: "j", slug: "My Topic", topic: "t_01ABCDEF", name: "My Topic"}
    assert "POLIANKA_JCODE_MANAGER_TOPIC=t_01ABCDEF" in Open.argv(r)
    assert "POLIANKA_JCODE_MANAGER_TOPIC=proj" in Open.argv(%{r | slug: "proj"})

    Api.put(:reply, %{"accepted" => true, "closed" => ["s_mgr"], "left_procs" => 0})
    assert {:print, text} = Open.close("t_01ABCDEF", tmp, opts)
    assert text =~ "closed topic"
    assert {:error, "polianka: bad topic slug" <> _} = Open.close("Bad Slug", tmp, opts)
  end

  test "quitting a topic's TUI closes the topic unless another TUI of it is attached (shell test)" do
    {out, code} =
      System.cmd("bash", ["test/cli/leave_test.sh"], stderr_to_stdout: true, env: [{"TMPDIR", System.tmp_dir!()}])

    assert code == 0, out
    refute out =~ "FAIL"
  end

  test "a live manager found by folder without a slug, no resume", %{tmp: tmp, opts: opts} do
    Api.put(:sessions, [
      %{"id" => "s3", "topic" => "foo-a1b2c3", "role" => "manager", "status" => "idle", "cwd" => tmp, "slug" => "foo"}
    ])

    Api.put({:info, "s3"}, %{home: "/h", run: "/r", jsid: "j3"})
    assert {:ok, %{slug: "foo", jsid: "j3"}} = Open.resolve(nil, tmp, opts)
    assert Enum.all?(Api.get(:handled, []), &(&1["op"] == "topic_attach"))
  end

  test "topic list: this folder's managers, newest first", %{tmp: tmp, opts: opts} do
    Api.put(:sessions, [
      %{
        "id" => "s1",
        "role" => "manager",
        "status" => "idle",
        "cwd" => tmp,
        "slug" => "alpha",
        "topic" => "t_a",
        "updated_at" => "2026-11-23T10:00"
      },
      %{"id" => "s2", "role" => "manager", "status" => "complete", "cwd" => tmp, "slug" => "done", "topic" => "t_d"},
      %{
        "id" => "s3",
        "role" => "manager",
        "status" => "idle",
        "cwd" => "/elsewhere",
        "slug" => "far",
        "topic" => "t_f"
      },
      %{"id" => "s4", "role" => "builder", "status" => "idle", "cwd" => tmp, "slug" => "kid", "topic" => "t_a"},
      %{
        "id" => "s5",
        "role" => "manager",
        "status" => "idle",
        "cwd" => tmp,
        "slug" => "beta",
        "topic" => "t_b",
        "updated_at" => "2026-11-22T09:00"
      }
    ])

    assert [%{slug: "alpha", host: "elixir"}, %{slug: "beta", host: "elixir", topic: "t_b"}] = Open.list(tmp, opts)

    assert {:print, "alpha\telixir\tidle\t2026-11-23T10:00\nbeta\telixir\tidle\t2026-11-22T09:00"} =
             Open.list_text(tmp, opts)
  end

  test "pjcode with no slug shows the picker (shell test)" do
    {out, code} =
      System.cmd("bash", ["test/cli/pjcode_picker_test.sh"],
        stderr_to_stdout: true,
        env: [{"TMPDIR", System.tmp_dir!()}, {"POLIANKA_TOPICS_DIR", Path.join(System.tmp_dir!(), "no-topics")}]
      )

    assert code == 0, out
    refute out =~ "FAIL"
  end

  test "a new topic is created natively with the folder and opened", %{tmp: tmp, opts: opts} do
    assert {:ok, r} = Open.resolve("fresh", tmp, opts)

    assert %{created: true, manager: "s_new", home: "/edge/home", run: "/edge/run", jsid: "session_new", slug: "fresh"} =
             r

    assert {"fresh", kw} = Api.get(:created)
    assert kw[:cwd] == tmp and kw[:slug] == "fresh" and kw[:host] == "edge1"
  end

  test "unknown folder without a slug is an error; bad slug rejected", %{tmp: tmp, opts: opts} do
    assert {:error, "no topic in " <> _} = Open.resolve(nil, tmp, opts)
    assert {:error, "polianka: no topic in " <> _} = Open.run(nil, tmp, %{}, opts)
    assert {:error, "bad topic slug" <> _} = Open.resolve("Bad Slug", tmp, opts)
    assert Api.get(:created) == nil
  end

  test "CLI routes `topic open` with --headless ignored", %{tmp: tmp, opts: opts} do
    Polianka.Config.put_test(:cli_open, opts)
    on_exit(fn -> Polianka.Config.delete_test(:cli_open) end)
    assert {:error, "polianka: no topic in " <> _} = CLI.run(["topic", "open", "--headless"], nil, tmp)
    assert {:exec, ["env" | _]} = CLI.run(["topic", "open", "fresh"], nil, tmp, %{})
  end

  test "channel bin maps a versioned jcode to builds/current" do
    assert Open.channel_bin("/h/.jcode/builds/versions/1.2/jcode", fn _ -> true end) == "/h/.jcode/builds/current/jcode"

    assert Open.channel_bin("/h/.jcode/builds/versions/1.2/jcode", fn _ -> false end) ==
             "/h/.jcode/builds/versions/1.2/jcode"

    assert Open.channel_bin("jcode") == "jcode"
  end

  test "an id-only topic (adopted, no slug) shows its human name, never the t_ id", %{tmp: tmp, opts: opts} do
    tid = "t_01M7XDFDD2KVA2AVE6Y65G7JGF"

    Api.put(:sessions, [
      %{"id" => "s9", "topic" => tid, "role" => "manager", "status" => "idle", "cwd" => tmp, "name" => "manager"}
    ])

    Api.put({:info, "s9"}, %{id: "s9", home: "/h9", run: "/r9", jsid: "j9"})
    Api.put({:tname, tid}, "jcode")
    assert [%{slug: "jcode", topic: ^tid}] = Open.list(tmp, opts)
    assert {:exec, argv} = Open.run(nil, tmp, %{}, opts)
    assert "POLIANKA_JCODE_MANAGER_TOPIC=jcode" in argv
    assert "POLIANKA_TOPIC_NAME=jcode" in argv
    assert Open.name_env("s9", Api) == ["POLIANKA_TOPIC_NAME=jcode", "JCODE_SESSION_LABEL=jcode"]
    assert Open.name_env("nope", Api) == []
    assert {:exec, _} = Open.run("jcode", tmp, %{}, opts)
    Api.put({:tname, tid}, nil)
    refute Enum.any?(Open.list(tmp, opts), &String.starts_with?(&1.slug, "t_"))
  end
end
