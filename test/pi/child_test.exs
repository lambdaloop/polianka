defmodule Polianka.Pi.ChildTest do
  @moduledoc """
  pi host launch details: extensions / polianka drop (G56), project trust, cache retention,
  env (G57), status/widget throttle (G58), abort quick return (G51).
  """
  use ExUnit.Case, async: true

  alias Polianka.Pi
  alias Polianka.Pi.{Child, Conn}

  @host Path.expand("../../pi-adapter/host.mjs", __DIR__)
  @node_test Path.expand("packages_test.mjs", __DIR__)

  describe "Child (pure)" do
    test "args: launch and user child_extensions, deduped; -ne; trust" do
      l = %{extensions: ["/a.ts"], user: %{"child_extensions" => ["/b.ts", "/a.ts"]}, no_extensions: true, project_trusted: false}
      assert Child.args(l) == ~w(--extension /a.ts --extension /b.ts --no-extensions --project-trusted no)
      assert Child.args(%{project_trusted: true}) == ~w(--project-trusted yes)
      assert Child.args(%{cmd: "node", args: []}) == []
    end

    test "cache retention: string, per mode, default, bad values" do
      assert Child.cache_retention(nil) == "short"
      assert Child.cache_retention(%{"child_cache_retention" => "long"}) == "long"
      per = %{"child_cache_retention" => %{"default" => "inherit", "research" => "long", "ops" => "bogus"}}
      assert Child.cache_retention(per, :research) == "long"
      assert Child.cache_retention(per, "ops") == "inherit"
      assert Child.cache_retention(per) == "inherit"
      assert Child.cache_retention(%{"child_cache_retention" => %{}}, "build") == "short"
      assert Child.cache_retention(%{"child_cache_retention" => 3}) == "short"
    end

    test "env: herdr vars unset, retention applied, the launch's own env wins" do
      env = Child.env(%{}, [{"FOO", "1"}])
      assert {"HERDR_PANE_ID", false} in env
      assert {"PI_CACHE_RETENTION", false} in env
      assert {"FOO", "1"} in env
      assert {"PI_CACHE_RETENTION", "long"} in Child.env(%{user: %{"child_cache_retention" => "long"}})
      refute Enum.any?(Child.env(%{user: %{"child_cache_retention" => "inherit"}}), &match?({"PI_CACHE_RETENTION", _}, &1))
      assert Enum.filter(Child.env(%{}, [{"PI_CACHE_RETENTION", "long"}]), &match?({"PI_CACHE_RETENTION", _}, &1)) ==
               [{"PI_CACHE_RETENTION", "long"}]
    end

    test "B34: root bounds git and the loader" do
      env = Child.env(%{root: "/w/proj"})
      assert {"GIT_CEILING_DIRECTORIES", "/w"} in env
      assert {"POLIANKA_PROJECT_ROOT", "/w/proj"} in env
      refute Enum.any?(Child.env(%{}), &match?({"GIT_CEILING_DIRECTORIES", _}, &1))
      assert Polianka.Edge.Runtime.keep_cwd(%{"read" => ["a"]}, %{"cwd" => "/w/p"}) == %{"read" => ["a"], "cwd" => "/w/p"}
      assert Polianka.Edge.Runtime.keep_cwd(%{"cwd" => "/x"}, %{"cwd" => "/w/p"}) == %{"cwd" => "/x"}
    end
  end

  test "pi-adapter/packages.mjs (node --test)" do
    node = System.find_executable("node") || flunk("node not on PATH")
    {out, code} = System.cmd(node, ["--test", @node_test], stderr_to_stdout: true)
    assert code == 0, out
  end

  describe "through the host" do
    setup do
      n = System.unique_integer([:positive])
      dir = Path.join(System.tmp_dir!(), "pch#{n}_#{System.pid()}")
      File.mkdir_p!(dir)
      sock = Path.join(dir, "e.sock")
      sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :sessions)
      start_supervised!({Polianka.Local, path: sock, name: Module.concat(__MODULE__, "L#{n}"), router: {Pi, :route_hello, []}})
      on_exit(fn -> File.rm_rf(dir) end)
      %{dir: dir, sock: sock, sup: sup, id: "pi_ch#{n}"}
    end

    defp start(c, extra) do
      node = System.find_executable("node") || flunk("node not on PATH")
      launch = Map.merge(%{cmd: node, args: [@host, "--backend", "fake", "--session-dir", Path.join(c.dir, "s")], sock: c.sock}, extra)
      {:ok, id} = Pi.start_topic(id: c.id, topic: "t", home: c.dir, sup: c.sup, launch: launch, tools: [])
      :ok = Conn.subscribe(id)
      assert_receive {:pi_event, ^id, %{"type" => "host_ready"}}, 10_000
      id
    end

    defp answer(id, text) do
      {:ok, _} = Conn.send_message(id, text)
      assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => out}}}, 5_000
      out
    end

    test "the host gets the child env and the extension / trust flags", c do
      System.put_env("HERDR_PANE_ID", "pane7")
      on_exit(fn -> System.delete_env("HERDR_PANE_ID") end)

      id =
        start(c, %{
          env: [{"PI_CACHE_RETENTION", "long"}],
          user: %{"child_extensions" => ["/x/e.ts"]},
          project_trusted: false
        })

      out = answer(id, ~s(sh:echo "pane=[$HERDR_PANE_ID] ret=[$PI_CACHE_RETENTION]"; tr '\\0' ' ' < /proc/$PPID/cmdline))
      assert out =~ "pane=[] ret=[long]"
      assert out =~ "--extension /x/e.ts --project-trusted no"
    end

    test "a burst of status updates reaches the edge as first + last", c do
      id = start(c, %{env: [{"POLIANKA_FIRE_MIN_MS", "200"}]})
      assert answer(id, "ui:status 20") == "status x20"
      Process.sleep(400)
      {:messages, ms} = Process.info(self(), :messages)
      texts = for {:pi_event, ^id, %{"type" => "ui_request", "method" => "setStatus", "statusText" => t}} <- ms, do: t
      assert texts == ["s1", "s20"]
    end

    test "abort answers quickly while pi is still unwinding", c do
      id = start(c, %{env: [{"POLIANKA_ABORT_QUICK_MS", "300"}, {"FAKE_PI_ABORT_MS", "1500"}, {"FAKE_PI_DELAY_MS", "3000"}]})
      {:ok, _} = Conn.send_message(id, "long")
      assert_receive {:pi_event, ^id, %{"type" => "agent_start"}}, 5_000
      t0 = System.monotonic_time(:millisecond)
      assert {:ok, %{"aborted" => true, "unwinding" => true}} = Conn.command(id, %{"type" => "abort"})
      assert System.monotonic_time(:millisecond) - t0 < 1_200
      assert_receive {:pi_event, ^id, %{"type" => "agent_end"}}, 5_000
    end
  end
end
