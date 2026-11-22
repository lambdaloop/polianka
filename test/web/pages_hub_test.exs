defmodule PoliankaWeb.PagesHubTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias PoliankaWeb.ExtHttp.HostStore
  alias PoliankaWeb.{Account, HubSettings, SessionModels}

  @endpoint PoliankaWeb.Endpoint

  defmodule FakeRead do
    defdelegate workstations, to: PoliankaWeb.Read
    defdelegate pairings_pending, to: PoliankaWeb.Read
    defdelegate pairing(c), to: PoliankaWeb.Read
    defdelegate about, to: PoliankaWeb.Read
    def topic_settings_row("t1"), do: {:ok, %{"id" => "t1", "name" => "alpha", "title" => "Alpha", "presence" => "away",
                                               "archived" => 0, "settings" => ~s({"auto_relaunch":true})}}
    def archived_topics, do: {:ok, [%{id: "t3", name: "old", title: "Old topic", archived: true}]}
    def result("r1"), do: {:ok, %{"id" => "r1", "title" => "Speedup 2x", "topic" => "t1", "session" => "n2", "summary" => "it is faster"}}
    def result(_), do: {:error, :not_found}
  end

  defmodule FakeActions do
    defp tell(m), do: send(Application.get_env(:polianka, :pages_test_pid), m)
    defdelegate decide_pair(c, a), to: PoliankaWeb.Actions
    defdelegate add_workstation(a), to: PoliankaWeb.Actions
    defdelegate revoke_workstation(a), to: PoliankaWeb.Actions
    def topic_settings(tid, patch, _), do: (tell({:settings, tid, patch}); {:ok, "c1"})
    def set_presence(tid, st, _), do: (tell({:presence, tid, st}); {:ok, "c2"})
    def archive_topic(tid, _), do: (tell({:archive, tid}); {:ok, %{}})
    def unarchive_topic(tid, _), do: (tell({:unarchive, tid}); {:ok, %{}})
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
    dir = Path.join(System.tmp_dir!(), "ppages-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = Application.get_env(:polianka, :data_dir)
    Application.put_env(:polianka, :data_dir, dir)
    Application.put_env(:polianka, :web_read, FakeRead)
    Application.put_env(:polianka, :web_actions, FakeActions)
    Application.put_env(:polianka, :pages_test_pid, self())
    HostStore.reset_rate_limits()
    Account.reset_limits()

    on_exit(fn ->
      if old, do: Application.put_env(:polianka, :data_dir, old), else: Application.delete_env(:polianka, :data_dir)
      Application.delete_env(:polianka, :web_read)
      Application.delete_env(:polianka, :web_actions)
      File.rm_rf!(dir)
    end)

    {:ok, conn: build_conn()}
  end

  test "pair: a workstation start shows on /pair, Approve lets the poll claim a token", %{conn: conn} do
    %{"code" => code, "pair_id" => pid, "poll_secret" => sec} = HostStore.start("lab1", "lab1.local", "10.0.0.5")
    {:ok, view, html} = live_isolated(conn, PoliankaWeb.PairLive, session: %{"code" => code})
    assert html =~ "lab1.local"
    view |> element("#approve") |> render_click()
    assert render(view) =~ "Approved"
    assert %{"state" => "claimed", "token" => tok} = HostStore.poll(pid, sec)
    assert {:ok, "lab1"} = HostStore.check(tok)
    # a second decision is refused, shown as a message
    assert view |> element("#code-form") |> render_submit(%{"code" => code}) =~ "claimed"
  end

  test "pair: unknown code says so; deny works", %{conn: conn} do
    {:ok, _v, html} = live_isolated(conn, PoliankaWeb.PairLive, session: %{"code" => "ZZZZ-ZZZZ"})
    assert html =~ "No pairing request"
    %{"code" => code} = HostStore.start("lab2", "h2", "10.0.0.6")
    {:ok, v, _} = live_isolated(conn, PoliankaWeb.PairLive, session: %{"code" => code})
    v |> element("#deny") |> render_click()
    assert HostStore.find(code)["state"] == "denied"
  end

  test "settings: add and revoke a workstation, change password, default models, data saver", %{conn: conn} do
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.SettingsLive, session: %{"user" => "lili", "live_socket_id" => "s1"})
    assert html =~ "Signed in as lili"
    v |> element("#add-host") |> render_submit(%{"alias" => "gpu7"})
    html = render(v)
    [_, tok] = Regex.run(~r/gpu7: (plk_[A-Za-z0-9_-]+)/, html) || flunk(html)
    assert {:ok, "gpu7"} = HostStore.check(tok)
    v |> element("#host-gpu7 button") |> render_click()
    assert HostStore.check(tok) == :error
    assert v |> element("#add-host") |> render_submit(%{"alias" => "bad name"}) =~ "letters, digits"

    assert v |> element("#pw-form") |> render_submit(%{"old" => "x", "new" => "longenough", "confirm" => "longenough"}) =~ "wrong"

    v |> element("#models-form") |> render_submit(%{"model_build" => "sonnet", "thinking_build" => "high"})
    assert SessionModels.default_for(nil, "build") == {"sonnet", "high"}
    assert v |> element("#models-form") |> render_submit(%{"thinking_ops" => "max"}) =~ "thinking must be"

    v |> element("#toggle-data-saver") |> render_click()
    assert HubSettings.get("data_saver:lili") == true
  end

  test "settings: sign-ins list, sign out other devices revokes them", %{conn: conn} do
    Account.record_login("lili", "s1", "1.1.1.1", "ff")
    Account.record_login("lili", "s2", "2.2.2.2", "phone")
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.SettingsLive, session: %{"user" => "lili", "live_socket_id" => "s1"})
    assert html =~ "phone" and html =~ "this device"
    v |> element("#revoke-others") |> render_click()
    refute Account.valid?("s2")
    assert Account.valid?("s1")
  end

  test "login brute force: 5 failures from one IP give 429", %{conn: _} do
    for _ <- 1..5, do: Account.failed("9.9.9.9")
    assert Account.limited?("9.9.9.9")
    refute Account.limited?("8.8.8.8")
  end

  test "topic settings: switches, presence, per-topic models, archive", %{conn: conn} do
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t1"})
    assert html =~ "Alpha" and html =~ "away"
    v |> element("#sw-auto_relaunch") |> render_click()
    assert_received {:settings, "t1", %{"auto_relaunch" => false}}
    v |> element("#sw-auto_approve_starts") |> render_click()
    assert_received {:settings, "t1", %{"auto_approve_starts" => true}}
    v |> element("#presence-present") |> render_click()
    assert_received {:presence, "t1", "present"}
    SessionModels.put(nil, %{"research" => %{"model" => "haiku"}})
    v |> element("#models-form") |> render_submit(%{"model_research" => "opus"})
    assert SessionModels.default_for("t1", "research") == {"opus", nil}
    assert SessionModels.default_for("t2", "research") == {"haiku", nil}
    v |> element("#archive-btn") |> render_click()
    assert_received {:archive, "t1"}
  end

  test "archive page lists archived topics and restores one", %{conn: conn} do
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.ArchiveLive)
    assert html =~ "Old topic"
    v |> element("#restore-t3") |> render_click()
    assert_received {:unarchive, "t3"}
  end

  test "/r/:rid shows a result and links its topic; unknown says not found", %{conn: conn} do
    {:ok, _v, html} = live_isolated(conn, PoliankaWeb.ResultLive, session: %{"rid" => "r1"})
    assert html =~ "Speedup 2x" and html =~ ~s(href="/t/t1/results") and html =~ ~s(href="/n/n2")
    {:ok, _v, html} = live_isolated(conn, PoliankaWeb.ResultLive, session: %{"rid" => "nope"})
    assert html =~ "not found"
  end

  test "routes exist" do
    paths = Enum.map(PoliankaWeb.Router.__routes__(), & &1.path)
    for p <- ~w(/settings /pair /archive /r/:rid /t/:tid/settings), do: assert(p in paths)
  end
end
