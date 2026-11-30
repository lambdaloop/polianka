defmodule PoliankaWeb.MenusTest do
  @moduledoc "⋯ menus, header chip popovers and model picker: the server half of scripts/click_check.py."
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint PoliankaWeb.Endpoint

  defmodule StubRead do
    def node("n1"),
      do:
        {:ok,
         %{
           id: "n1",
           name: "worker-a",
           status: "idle",
           model: "claude-opus",
           thinking: "high",
           topic: "t1",
           topic_name: "Topic One",
           cost_usd: 1.25,
           rollup_cost: 3.5,
           access: %{"read" => ["**"]}
         }}

    def node("m1"),
      do:
        {:ok,
         %{
           id: "m1",
           name: "manager",
           status: "working",
           is_root: true,
           model: "claude-opus",
           thinking: "high",
           topic: "t1",
           topic_name: "Topic One",
           access: %{"read" => ["**"]}
         }}

    def node(_), do: {:error, :not_found}
    def transcript("m1", _), do: {:ok, %{entries: [], cursor: nil}}
    def transcript("n1", _), do: {:ok, %{entries: [%{entry_id: "1", kind: "user", text: "hello"}], cursor: nil}}
    def open_asks(_), do: {:ok, []}
    def models(_), do: {:ok, %{models: [], current: "claude-opus", effort: "high"}}
  end

  defmodule StubActions do
    defp tell(m), do: send(:persistent_term.get(:menus_test_pid), m)

    def archive(nid) do
      tell({:act, :archive, nid})
      if :persistent_term.get({__MODULE__, :fail}, false), do: {:error, :offline_node}, else: {:ok, "c1"}
    end

    def pause(nid),
      do:
        (
          tell({:act, :pause, nid})
          {:ok, "c2"}
        )
  end

  defmodule Host do
    use Phoenix.LiveView

    def mount(_, _, s),
      do:
        (
          Process.put(:plk_side_menu, true)
          {:ok, s}
        )

    def render(assigns), do: ~H(<.live_component module={PoliankaWeb.Controls.SideMenu} id="side-smenu" />)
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
    :persistent_term.put(:menus_test_pid, self())
    :persistent_term.put({StubActions, :fail}, false)
    {:ok, conn: build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})}
  end

  defp open_menu(lv), do: lv |> element("button[aria-label='Session menu']") |> render_click()

  test "session ⋯: an action closes the sheet and ⋯ opens it again (no toggle desync)", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    refute has_element?(lv, "dialog.smenu")
    open_menu(lv)
    assert has_element?(lv, "dialog.smenu[open]")
    lv |> element("dialog.smenu button", "Archive") |> render_click()
    assert_receive {:act, :archive, "n1"}
    _ = render(lv)
    refute has_element?(lv, "dialog.smenu")
    open_menu(lv)
    assert has_element?(lv, "dialog.smenu[open]")
    # pressing ⋯ again while open keeps it open (explicit open, not a toggle)
    open_menu(lv)
    assert has_element?(lv, "dialog.smenu[open]")
  end

  test "session ⋯: a failing action keeps the sheet open with the error (no crash)", %{conn: conn} do
    :persistent_term.put({StubActions, :fail}, true)
    {:ok, lv, _} = live(conn, "/n/n1")
    open_menu(lv)
    html = lv |> element("dialog.smenu button", "Archive") |> render_click()
    assert html =~ "offline"
    assert has_element?(lv, "dialog.smenu[open] .warn")
  end

  test "session ⋯: Close, Esc and the complete dialog's Cancel all close it; reopen works", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    open_menu(lv)
    lv |> element("dialog.smenu [data-dlg-close]") |> render_click()
    refute has_element?(lv, "dialog.smenu")

    open_menu(lv)
    assert render(lv) =~ ~s(phx-key="Escape")
    lv |> element("dialog.smenu") |> render_keydown(%{"key" => "Escape"})
    refute has_element?(lv, "dialog.smenu")

    open_menu(lv)
    lv |> element("dialog.smenu button", "Mark complete") |> render_click()
    assert has_element?(lv, "dialog.cdlg[open]")
    lv |> element("dialog.cdlg [data-dlg-close]") |> render_click()
    refute has_element?(lv, "dialog.cdlg")
    open_menu(lv)
    assert has_element?(lv, "dialog.smenu[open]")
  end

  test "header chips: cost owns a popover, access is per topic (no per-session access button)", %{conn: conn} do
    {:ok, lv, html} = live(conn, "/n/n1")
    refute has_element?(lv, ".shead .chip.acc")
    refute has_element?(lv, "#accpop-n1")

    for {chip, pop} <- [{"button.cost", "#costpop-n1"}] do
      assert has_element?(lv, ".shead #{chip}[aria-controls]")
      assert has_element?(lv, "#{pop}.chpop[hidden]")
    end

    refute has_element?(lv, ".shead .chip.view")
    # a session with no cost yet still shows a clickable "$0", never an empty button
    assert PoliankaWeb.Sidebar.money(nil, "$0") == "$0"
    assert PoliankaWeb.Sidebar.money(0, "$0") == "$0"
    assert PoliankaWeb.Sidebar.money(2.5, "$0") == PoliankaWeb.Sidebar.money(2.5)
    assert html =~ "With sub-sessions"
  end

  test "model picker and transcript details keep their browser-owned `open` across patches", %{conn: conn} do
    {:ok, _lv, html} = live(conn, "/n/n1")
    [details] = Regex.run(~r/<details[^>]*class="modelsel"[^>]*>/, html)
    assert details =~ "phx-mounted"
    assert details =~ "ignore_attrs"
  end

  test "sidebar ⋯ host: open loads the session's menu, Close removes it, reopen gives a fresh sheet" do
    {:ok, lv, html} = live_isolated(build_conn(), Host)
    refute html =~ "<dialog"
    lv |> with_target("#side-smenu") |> render_click("open", %{"id" => "n1"})
    assert has_element?(lv, "dialog.smenu[open]", "worker-a")
    lv |> element("dialog.smenu [data-dlg-close]") |> render_click()
    refute has_element?(lv, "dialog.smenu")
    lv |> with_target("#side-smenu") |> render_click("open", %{"id" => "n1"})
    lv |> element("dialog.smenu button", "Archive") |> render_click()
    assert_receive {:act, :archive, "n1"}
    refute has_element?(lv, "dialog.smenu[open]")
    lv |> with_target("#side-smenu") |> render_click("open", %{"id" => "n1"})
    assert has_element?(lv, "dialog.smenu[open]")
    # unknown id: nothing opens, no crash
    lv |> with_target("#side-smenu") |> render_click("open", %{"id" => "nope"})
    refute has_element?(lv, "dialog.smenu")
  end

  defp items(html), do: Regex.scan(~r/data-mi="([^"]+)"/, html, capture: :all_but_first) |> List.flatten()

  test "topic ⋯: the sidebar topic row and the topic page open the same topic menu", %{conn: conn} do
    {:ok, page, _} = live(conn, "/n/m1")
    open_menu(page)
    on_page = page |> element("dialog.smenu") |> render()

    {:ok, side, _} = live_isolated(build_conn(), Host)

    side
    |> with_target("#side-smenu")
    |> render_click("open_topic", %{"tid" => "t1", "name" => "Topic One", "manager" => "m1"})

    in_side = side |> element("dialog.smenu") |> render()

    topic = ~w(rename settings model where relaunch tops archive_topic)
    assert items(on_page) == topic
    assert items(in_side) == topic

    labels = [
      "✎ Rename topic",
      "⚙ Topic settings",
      "◇ Model",
      "✎ Where to",
      "⟳ Restart manager",
      "Merge, move or undo…",
      "🗄 Archive topic…"
    ]

    for l <- labels, do: assert(on_page =~ l and in_side =~ l, l)

    for gone <- ["Pause", "Clear queue", "Handoff", "Copy id", "Archive all completed", "Open chat", "Open report"],
        do: refute(on_page =~ gone or in_side =~ gone, gone)
  end
end
