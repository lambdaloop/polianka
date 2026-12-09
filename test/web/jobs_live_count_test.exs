defmodule PoliankaWeb.JobsLiveCountTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint PoliankaWeb.Endpoint

  defmodule StubRead do
    def node("n1"), do: {:ok, %{"id" => "n1", "name" => "lead", "topic" => "t1", "status" => "running", "model" => "m"}}
    def node(_), do: {:error, :not_found}

    def topic("t1"),
      do:
        {:ok,
         %{
           topic: %{"online" => true},
           sessions: [%{"id" => "n1", "name" => "lead", "topic" => "t1", "status" => "running"}]
         }}

    def watches("t1"), do: {:ok, []}
    def transcript("n1", _), do: {:ok, %{entries: [], cursor: nil}}
    def open_asks(_), do: {:ok, []}
    def models(_), do: {:ok, %{models: [], current: "m", effort: "high"}}

    # the page reads ask for projected rows; these stubs ignore the options
    def table(t, tb, _opts), do: table(t, tb)

    def table("t1", "subagents") do
      now = System.os_time(:second)
      n = :persistent_term.get({__MODULE__, :n}, 1)

      {:ok,
       for(
         i <- 1..n,
         do: %{
           "id" => "bg:#{i}",
           "node" => "n1",
           "kind" => "task",
           "name" => "job#{i}",
           "status" => "running",
           "started_at" => now |> Kernel.-(60) |> DateTime.from_unix!() |> DateTime.to_iso8601()
         }
       )}
    end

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
    on_exit(fn -> Application.delete_env(:polianka, :test_web_read) end)
    :ok
  end

  test "job events update the header job count without a reload" do
    :persistent_term.put({StubRead, :n}, 1)
    conn = build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})
    {:ok, lv, _} = live(conn, "/n/n1")
    assert render(lv) =~ ~r/data-jobs-pop="n1"/

    :persistent_term.put({StubRead, :n}, 3)
    send(lv.pid, {:events, [%{"type" => "subagent.updated", "node" => "n1", "id" => "e1"}]})
    send(lv.pid, :jobs_refresh)
    assert :sys.get_state(lv.pid).socket.assigns.jb.n == 3

    :persistent_term.put({StubRead, :n}, 2)
    send(lv.pid, :jobs_tick)
    assert :sys.get_state(lv.pid).socket.assigns.jb.n == 2
  end

  test "job_event? picks sub-agent, watch and session status events" do
    assert PoliankaWeb.SessionLive.job_event?(%{"type" => "subagent.updated"})
    assert PoliankaWeb.SessionLive.job_event?(%{type: "watch.fired"})
    refute PoliankaWeb.SessionLive.job_event?(%{"type" => "post.created"})
  end
end
