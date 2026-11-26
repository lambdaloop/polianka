defmodule PoliankaWeb.SubagentLiveTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint PoliankaWeb.Endpoint

  defmodule Src do
    def topic_of("n1"), do: {:ok, "t1"}
    def topic_of(_), do: {:error, :not_found}

    def table("t1", "subagents"),
      do: {:ok, [%{"node" => "n1", "id" => "swarm:s1", "name" => "parser", "kind" => "agent", "status" => "running"}]}

    def table("t1", "subagent_messages"),
      do:
        {:ok,
         [
           %{
             "node" => "n1",
             "subagent" => "swarm:s1",
             "entry_id" => "m5",
             "dir" => "to_parent",
             "from_name" => "parser",
             "to_name" => "parent",
             "text" => "parser fixed",
             "ts" => "2"
           },
           %{
             "node" => "n1",
             "subagent" => "swarm:s1",
             "entry_id" => "m2",
             "dir" => "from_parent",
             "from_name" => "parent",
             "to_name" => "parser",
             "text" => "fix the parser",
             "ts" => "1"
           },
           %{"node" => "n1", "subagent" => "swarm:other", "entry_id" => "x", "text" => "not mine", "ts" => "0"}
         ]}

    def table(_, _), do: {:ok, []}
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

  setup do
    Polianka.Config.put_test(:test_subagent_src, Src)
    Polianka.Config.put_test(:host_pull_cmd, fn _, _, _, _ -> {:error, "the workstation is offline"} end)

    on_exit(fn ->
      Polianka.Config.delete_test(:test_subagent_src)
      Polianka.Config.delete_test(:host_pull_cmd)
    end)
  end

  test "shows the sub-agent row and its messages in order" do
    {:ok, _v, html} =
      live_isolated(build_conn(), PoliankaWeb.SubagentLive,
        session: %{"params" => %{"nid" => "n1", "sid" => "swarm:s1"}}
      )

    assert html =~ "parser"
    assert html =~ "running"
    {a, b} = {:binary.match(html, "fix the parser"), :binary.match(html, "parser fixed")}
    assert elem(a, 0) < elem(b, 0)
    refute html =~ "not mine"
  end

  test "unknown node renders empty" do
    {:ok, _v, html} =
      live_isolated(build_conn(), PoliankaWeb.SubagentLive, session: %{"params" => %{"nid" => "zz", "sid" => "x"}})

    assert html =~ "No messages yet."
  end

  test "R49: the page issues subagent_pull and shows the pulled transcript, Pull more pages on" do
    me = self()

    Polianka.Config.put_test(:host_pull_cmd, fn nid, op, args, _ ->
      send(me, {:cmd, nid, op, args})

      case args["since"] do
        nil ->
          {:ok,
           %{
             "entries" => [%{"id" => "a1", "role" => "assistant", "ts" => "3", "text" => "reading lexer.ex"}],
             "more" => true
           }}

        "a1" ->
          {:ok,
           %{
             "entries" => [%{"id" => "a2", "role" => "assistant", "ts" => "4", "text" => "tests pass"}],
             "more" => false
           }}
      end
    end)

    {:ok, v, _} =
      live_isolated(build_conn(), PoliankaWeb.SubagentLive,
        session: %{"params" => %{"nid" => "n1", "sid" => "swarm:s1"}}
      )

    assert_receive {:cmd, "n1", "subagent_pull", %{"subagent" => "swarm:s1", "since" => nil}}
    html = render_async(v)
    assert html =~ "reading lexer.ex"
    assert html =~ "Pull more"
    html = v |> element("#sub-pull button") |> render_click()
    assert_receive {:cmd, "n1", "subagent_pull", %{"since" => "a1"}}
    html = if html =~ "tests pass", do: html, else: render_async(v)
    assert html =~ "tests pass"
    assert html =~ "Pull again"
  end

  test "R49: a failed pull says why and keeps the hub's messages" do
    {:ok, v, _} =
      live_isolated(build_conn(), PoliankaWeb.SubagentLive,
        session: %{"params" => %{"nid" => "n1", "sid" => "swarm:s1"}}
      )

    html = render_async(v)
    assert html =~ "Could not pull: the workstation is offline"
    assert html =~ "fix the parser"
  end

  test "R49: no row, no pull" do
    me = self()

    Polianka.Config.put_test(:host_pull_cmd, fn _, op, _, _ ->
      send(me, {:cmd, op})
      {:error, "x"}
    end)

    {:ok, _v, _} =
      live_isolated(build_conn(), PoliankaWeb.SubagentLive, session: %{"params" => %{"nid" => "zz", "sid" => "x"}})

    refute_receive {:cmd, _}, 100
  end
end
