defmodule PoliankaWeb.InboxSubscribeTest do
  @moduledoc """
  Regression: InboxLive.load/1 subscribed to every topic's PubSub channel on each reload, so each
  event was delivered once per past reload and triggered that many more reloads.
  """
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint PoliankaWeb.Endpoint

  defmodule StubRead do
    def topics do
      n = :persistent_term.get({__MODULE__, :n}, 1)
      {:ok, for(i <- 1..n, do: %{"id" => "t#{i}", "title" => "Topic #{i}"})}
    end

    # the page reads ask for projected rows; these stubs ignore the options
    def table(t, tb, _opts), do: table(t, tb)

    def table(_, _), do: {:ok, []}
  end

  setup_all do
    Application.put_env(
      :polianka,
      PoliankaWeb.Endpoint,
      Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
        secret_key_base: String.duplicate("k", 64),
        server: false
      )
    )

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    unless Process.whereis(PoliankaWeb.Endpoint), do: start_supervised!(PoliankaWeb.Endpoint)
    Application.put_env(:polianka, :test_web_read, StubRead)

    on_exit(fn ->
      Application.delete_env(:polianka, :test_web_read)
      :persistent_term.erase({StubRead, :n})
    end)

    :ok
  end

  defp subs(pid, topic), do: Polianka.PubSub |> Registry.lookup(topic) |> Enum.count(&(elem(&1, 0) == pid))

  defp reload(lv) do
    # every events message re-runs load/1 unless every topic is folded-live, which these ids never are
    send(lv.pid, {:events, []})
    :sys.get_state(lv.pid)
  end

  test "repeated reloads keep exactly one subscription per topic" do
    :persistent_term.put({StubRead, :n}, 2)
    conn = build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})
    {:ok, lv, _} = live(conn, "/inbox")

    assert subs(lv.pid, "topic:t1") == 1
    assert subs(lv.pid, "topic:t2") == 1

    for _ <- 1..4, do: reload(lv)

    assert subs(lv.pid, "topic:t1") == 1
    assert subs(lv.pid, "topic:t2") == 1
  end

  test "a topic that appears later is subscribed once, existing ones are not doubled" do
    :persistent_term.put({StubRead, :n}, 1)
    conn = build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})
    {:ok, lv, _} = live(conn, "/inbox")
    assert subs(lv.pid, "topic:t1") == 1
    assert subs(lv.pid, "topic:t2") == 0

    :persistent_term.put({StubRead, :n}, 2)
    reload(lv)
    reload(lv)

    assert subs(lv.pid, "topic:t1") == 1
    assert subs(lv.pid, "topic:t2") == 1
  end
end
