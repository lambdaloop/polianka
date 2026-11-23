defmodule PoliankaWeb.SubagentLiveTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint PoliankaWeb.Endpoint

  defmodule Src do
    def topic_of("n1"), do: {:ok, "t1"}
    def topic_of(_), do: {:error, :not_found}
    def table("t1", "subagents"), do: {:ok, [%{"node" => "n1", "id" => "swarm:s1", "name" => "parser", "kind" => "agent", "status" => "running"}]}
    def table("t1", "subagent_messages"), do: {:ok, [
      %{"node" => "n1", "subagent" => "swarm:s1", "entry_id" => "m5", "dir" => "to_parent", "from_name" => "parser", "to_name" => "parent", "text" => "parser fixed", "ts" => "2"},
      %{"node" => "n1", "subagent" => "swarm:s1", "entry_id" => "m2", "dir" => "from_parent", "from_name" => "parent", "to_name" => "parser", "text" => "fix the parser", "ts" => "1"},
      %{"node" => "n1", "subagent" => "swarm:other", "entry_id" => "x", "text" => "not mine", "ts" => "0"}]}
    def table(_, _), do: {:ok, []}
  end

  setup_all do
    unless Process.whereis(PoliankaWeb.Endpoint) do
      Application.put_env(:polianka, PoliankaWeb.Endpoint,
        Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []), secret_key_base: String.duplicate("k", 64), server: false))
      {:ok, pid} = PoliankaWeb.Endpoint.start_link()
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    end
    :ok
  end

  setup do
    Application.put_env(:polianka, :subagent_src, Src)
    on_exit(fn -> Application.delete_env(:polianka, :subagent_src) end)
  end

  test "shows the sub-agent row and its messages in order" do
    {:ok, _v, html} = live_isolated(build_conn(), PoliankaWeb.SubagentLive, session: %{"params" => %{"nid" => "n1", "sid" => "swarm:s1"}})
    assert html =~ "parser"
    assert html =~ "running"
    {a, b} = {:binary.match(html, "fix the parser"), :binary.match(html, "parser fixed")}
    assert elem(a, 0) < elem(b, 0)
    refute html =~ "not mine"
  end

  test "unknown node renders empty" do
    {:ok, _v, html} = live_isolated(build_conn(), PoliankaWeb.SubagentLive, session: %{"params" => %{"nid" => "zz", "sid" => "x"}})
    assert html =~ "No messages yet."
  end
end
