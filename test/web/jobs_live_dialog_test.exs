defmodule PoliankaWeb.JobsLiveDialogTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint PoliankaWeb.Endpoint

  defmodule DlgRead do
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
    Application.put_env(:polianka, :test_web_read, DlgRead)
    on_exit(fn -> Application.delete_env(:polianka, :test_web_read) end)
    :ok
  end

  test "an open job list refreshes on job events and the tick, closed it stays out" do
    :persistent_term.put({DlgRead, :n}, 1)
    conn = build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})
    {:ok, lv, _} = live(conn, "/n/n1")
    refute has_element?(lv, "#jobs-dlg")

    html = render_hook(lv, "jobs_open", %{})
    assert html =~ ~s(id="jobs-dlg")
    assert html =~ "1 running"
    assert has_element?(lv, "#jobs-dlg[data-live]")

    :persistent_term.put({DlgRead, :n}, 3)
    send(lv.pid, {:events, [%{"type" => "subagent.updated", "node" => "n1", "id" => "e1"}]})
    send(lv.pid, :jobs_refresh)
    html = render(lv)
    assert html =~ "3 running"
    assert html =~ "job3"

    :persistent_term.put({DlgRead, :n}, 2)
    send(lv.pid, :jobs_tick)
    html = render(lv)
    assert html =~ "2 running"
    refute html =~ "job3"

    render_hook(lv, "jobs_close", %{})
    refute has_element?(lv, "#jobs-dlg")
    :persistent_term.put({DlgRead, :n}, 4)
    send(lv.pid, :jobs_tick)
    refute render(lv) =~ "4 running"
  end
end
