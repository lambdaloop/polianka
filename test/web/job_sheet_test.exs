defmodule PoliankaWeb.JobSheetTest do
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest
  @endpoint PoliankaWeb.Endpoint

  defmodule StubRead do
    def node("n1"), do: {:ok, %{"id" => "n1", "name" => "lead", "topic" => "t1", "status" => "running"}}
    def node(_), do: {:error, :not_found}

    def topic("t1"),
      do:
        {:ok,
         %{
           topic: %{"online" => true},
           sessions: [%{"id" => "n1", "name" => "lead", "topic" => "t1", "status" => "running"}]
         }}

    def watches("t1"), do: {:ok, []}

    # the page reads ask for projected rows; these stubs ignore the options
    def table(t, tb, _opts), do: table(t, tb)

    def table("t1", "subagents") do
      now = System.os_time(:second)

      {:ok,
       [
         %{
           "id" => "bg:7",
           "node" => "n1",
           "kind" => "task",
           "name" => "pytest",
           "status" => "running",
           "started_at" => PoliankaWeb.JobSheetTest.iso_pub(now - 3600)
         }
       ]}
    end
  end

  def iso_pub(t), do: t |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defmodule StubActions do
    defp tell(m), do: send(:persistent_term.get(:js_test_pid), m)

    def job_tail(nid, job, lines, _opts) do
      tell({:tail, nid, job["jid"], lines})
      {:ok, %{lines: ["collected 12 items", "test_a.py ....  [ 40%]"], source: "host"}}
    end

    def job_stop(nid, jid, _opts),
      do:
        (
          tell({:stop, nid, jid})
          {:ok, "c1"}
        )
  end

  defmodule Host do
    use Phoenix.LiveView
    on_mount PoliankaWeb.JobSheet
    def mount(_params, session, socket), do: {:ok, assign(socket, nid: "n1", job_sheet: session["job"])}
    def render(assigns), do: ~H"<div><PoliankaWeb.JobSheet.sheet nid={@nid} job={@job_sheet} /></div>"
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
    Application.put_env(:polianka, :test_web_actions, StubActions)

    on_exit(fn ->
      Application.delete_env(:polianka, :test_web_read)
      Application.delete_env(:polianka, :test_web_actions)
    end)

    :ok
  end

  setup do
    :persistent_term.put(:js_test_pid, self())
    :ok
  end

  test "?job= drives the sheet assign" do
    s = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, job_sheet: nil, job_sheet_timer: false}}
    {:cont, s1} = PoliankaWeb.JobSheet.params_hook(%{"job" => "bg:7"}, "/n/n1?job=bg:7", s)
    assert s1.assigns.job_sheet == "bg:7"
    {:cont, s2} = PoliankaWeb.JobSheet.params_hook(%{}, "/n/n1", s1)
    assert s2.assigns.job_sheet == nil
  end

  test "no job, no sheet" do
    {:ok, _lv, html} = live_isolated(Phoenix.ConnTest.build_conn(), Host, session: %{})
    refute html =~ "jsheet"
  end

  test "sheet shows the job, its tail, polls on tick, stops behind a confirm" do
    {:ok, lv, _} = live_isolated(Phoenix.ConnTest.build_conn(), Host, session: %{"job" => "bg:7"})
    assert_receive {:tail, "n1", "bg:7", 40}, 5_000
    # the tail call runs in the component's async task: wait for its result to land, not a fixed delay
    html = render_async(lv, 5_000)
    assert html =~ "pytest"
    assert html =~ "bg task · running 1h 00m"
    assert html =~ "test_a.py ....  [ 40%]"
    assert html =~ "live, following"
    assert html =~ ~s(data-confirm="Stop pytest?)
    send(lv.pid, :job_sheet_tick)
    assert_receive {:tail, "n1", "bg:7", 40}, 5_000
    render_async(lv, 5_000)
    lv |> element("#jsheet-full") |> render_click()
    assert_receive {:tail, "n1", "bg:7", 500}, 5_000
    render_async(lv, 5_000)
    lv |> element("#jsheet-stop") |> render_click()
    assert_receive {:stop, "n1", "bg:7"}, 5_000
    assert render_async(lv, 5_000) =~ "Stop sent."
  end

  test "a job that is gone says so" do
    {:ok, lv, _} = live_isolated(Phoenix.ConnTest.build_conn(), Host, session: %{"job" => "bg:nope"})
    assert render_async(lv, 5_000) =~ "no longer listed"
  end
end
