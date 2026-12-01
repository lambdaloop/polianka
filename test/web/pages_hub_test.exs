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

    def topic_settings_row("t1"),
      do:
        {:ok,
         %{
           "id" => "t1",
           "name" => "alpha",
           "title" => "Alpha",
           "presence" => "away",
           "archived" => 0,
           "settings" => ~s({"auto_relaunch":true})
         }}

    def topic_settings_row("t2"),
      do:
        {:ok,
         %{
           "id" => "t2",
           "name" => "jcode",
           "presence" => "away",
           "archived" => 0,
           "settings" => %{
             "project_roots" => [
               %{"path" => "/groups/karashchuk/home/karashchukl/projects/pi/jcode", "by" => "human", "at" => "x"}
             ]
           }
         }}

    def archived_topics, do: {:ok, [%{id: "t3", name: "old", title: "Old topic", archived: true}]}
    def table(_, "grants"), do: {:ok, Application.get_env(:polianka, :pages_test_grants, [])}

    def result("r1"),
      do:
        {:ok, %{"id" => "r1", "title" => "Speedup 2x", "topic" => "t1", "session" => "n2", "summary" => "it is faster"}}

    def result(_), do: {:error, :not_found}
  end

  defmodule FakeActions do
    defp tell(m), do: send(Application.get_env(:polianka, :pages_test_pid), m)
    defdelegate decide_pair(c, a), to: PoliankaWeb.Actions
    defdelegate add_workstation(a), to: PoliankaWeb.Actions
    defdelegate revoke_workstation(a), to: PoliankaWeb.Actions

    def topic_settings(tid, patch, _),
      do:
        (
          tell({:settings, tid, patch})
          {:ok, "c1"}
        )

    def set_presence(tid, st, _),
      do:
        (
          tell({:presence, tid, st})
          {:ok, "c2"}
        )

    def archive_topic(tid, _),
      do:
        (
          tell({:archive, tid})
          {:ok, %{}}
        )

    def unarchive_topic(tid, _),
      do:
        (
          tell({:unarchive, tid})
          {:ok, %{}}
        )

    def set_delegation(tid, d, _),
      do:
        (
          tell({:delegation, tid, d})
          {:ok, "c3"}
        )

    def allow_all_actions(tid, w, _),
      do:
        (
          tell({:allow_all, tid, w})
          {:ok, "c4"}
        )

    def set_project_roots(tid, l, _),
      do:
        (
          tell({:roots, tid, l})
          {:ok, "c6"}
        )

    def revoke_policy(pid, opts),
      do:
        (
          tell({:revoke, pid, opts})
          {:ok, "c5"}
        )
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
    dir = Path.join(System.tmp_dir!(), "ppages-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = Application.get_env(:polianka, :data_dir)
    Polianka.Config.put_test(:data_dir, dir)
    Polianka.Config.put_test(:test_web_read, FakeRead)
    Polianka.Config.put_test(:test_web_actions, FakeActions)
    Application.put_env(:polianka, :pages_test_pid, self())
    HostStore.reset_rate_limits()
    Account.reset_limits()

    on_exit(fn ->
      if old, do: Polianka.Config.put_test(:data_dir, old), else: Polianka.Config.delete_test(:data_dir)
      Polianka.Config.delete_test(:test_web_read)
      Polianka.Config.delete_test(:test_web_actions)
      File.rm_rf(dir)
    end)

    {:ok, conn: build_conn()}
  end

  test "settings: add and revoke a workstation, change password, default models, data saver", %{conn: conn} do
    {:ok, v, html} =
      live_isolated(conn, PoliankaWeb.SettingsLive, session: %{"user" => "lili", "live_socket_id" => "s1"})

    assert html =~ "Signed in as lili"
    assert html =~ ~s(id="paths-in-use")
    v |> element("#add-host") |> render_submit(%{"alias" => "gpu7"})
    html = render(v)
    [_, tok] = Regex.run(~r/gpu7: (plk_[A-Za-z0-9_-]+)/, html) || flunk(html)
    assert {:ok, "gpu7"} = HostStore.check(tok)
    v |> element("#host-gpu7 button") |> render_click()
    assert HostStore.check(tok) == :error
    assert v |> element("#add-host") |> render_submit(%{"alias" => "bad name"}) =~ "letters, digits"

    assert v |> element("#pw-form") |> render_submit(%{"old" => "x", "new" => "longenough", "confirm" => "longenough"}) =~
             "wrong"

    v |> element("#models-form") |> render_submit(%{"model_build" => "sonnet", "thinking_build" => "high"})
    assert SessionModels.default_for(nil, "build") == {"sonnet", "high"}
    assert v |> element("#models-form") |> render_submit(%{"thinking_ops" => "max"}) =~ "thinking must be"

    assert render(v) =~ ~s(data-ds-mode="auto")
    v |> element("#ds-on") |> render_click()
    assert HubSettings.get("data_saver:lili") == "on"
    assert render(v) =~ ~s(data-ds-mode="on")
    v |> element("#ds-off") |> render_click()
    assert HubSettings.get("data_saver:lili") == "off"
    # 112: app.js consumes the stored mode (localStorage plk.ds, cookie plk_ds, html.data-saver)
    js = File.read!(Path.join(:code.priv_dir(:polianka), "static/app.js"))
    assert js =~ "[data-ds-mode]" and js =~ "plk_ds=" and js =~ "data-saver"
  end

  test "settings: sign-ins list, sign out other devices revokes them", %{conn: conn} do
    Account.record_login("lili", "s1", "1.1.1.1", "ff")
    Account.record_login("lili", "s2", "2.2.2.2", "phone")

    {:ok, v, html} =
      live_isolated(conn, PoliankaWeb.SettingsLive, session: %{"user" => "lili", "live_socket_id" => "s1"})

    assert html =~ "phone" and html =~ "this device"
    v |> element("#revoke-others") |> render_click()
    refute Account.valid?("s2")
    assert Account.valid?("s1")
  end

  test "audit b2#5: limiter keyed per {ip, user} with backoff; XFF only from a loopback proxy", %{conn: _} do
    Account.reset_limits()
    for _ <- 1..4, do: Account.failed({"127.0.0.1", "eve"})
    refute Account.limited?({"127.0.0.1", "eve"})
    Account.failed({"127.0.0.1", "eve"})
    assert Account.limited?({"127.0.0.1", "eve"})
    w = Account.retry_after({"127.0.0.1", "eve"})
    assert w > 0 and w <= 5_000
    # the owner behind the same proxy address is not locked out
    refute Account.limited?({"127.0.0.1", "lili"})
    assert Account.backoff_ms(6) == 10_000 and Account.backoff_ms(40) == 300_000
    c = Phoenix.ConnTest.build_conn() |> Plug.Conn.put_req_header("x-forwarded-for", "6.6.6.6, 100.64.1.2")
    assert PoliankaWeb.ClientIp.get(%{c | remote_ip: {127, 0, 0, 1}}) == "100.64.1.2"
    assert PoliankaWeb.ClientIp.get(%{c | remote_ip: {10, 0, 0, 5}}) == "10.0.0.5"
    Account.reset_limits()
  end

  test "login brute force: 5 failures from one IP give 429", %{conn: _} do
    for _ <- 1..5, do: Account.failed("9.9.9.9")
    assert Account.limited?("9.9.9.9")
    refute Account.limited?("8.8.8.8")
  end

  @tag :tmp_dir
  test "settings: configuration rows show the winning layer and saving writes the user file", %{conn: conn, tmp_dir: d} do
    f = Path.join(d, "user.toml")
    Application.put_env(:polianka, :config_user_file, f)

    on_exit(fn ->
      Application.delete_env(:polianka, :config_user_file)
      Polianka.Config.reload(project: nil, user: nil)
    end)

    {:ok, v, html} =
      live_isolated(conn, PoliankaWeb.SettingsLive, session: %{"user" => "lili", "live_socket_id" => "s1"})

    assert html =~ ~s(id="cfg-ack_clear_ms")
    refute html =~ ~s(id="cfg-session_stall_ms")
    assert v |> element("#cfg-ack_clear_ms") |> render() =~ ~s(data-source="default")
    v |> element("#cfg-ack_clear_ms form") |> render_submit(%{"key" => "ack_clear_ms", "value" => "4321"})
    assert File.read!(f) =~ "ack_clear_ms = 4321"
    assert v |> element("#cfg-ack_clear_ms") |> render() =~ ~s(data-source="user")
    assert render(v) =~ "4321"

    assert v |> element("#cfg-ack_clear_ms form") |> render_submit(%{"key" => "ack_clear_ms", "value" => "x"}) =~
             "whole number"

    v |> element("#cfg-ack_clear_ms form") |> render_submit(%{"key" => "ack_clear_ms", "value" => ""})
    refute File.read!(f) =~ "ack_clear_ms"
  end

  test "topic settings: only topic-scoped keys are listed, with their layer", %{conn: conn} do
    Polianka.Config.put_topic("t1", %{tool_deadline_ms: 77})
    on_exit(fn -> Polianka.Config.put_topic("t1", %{}) end)
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t1"})
    assert html =~ ~s(id="cfg-tool_deadline_ms")
    refute html =~ ~s(id="cfg-ack_clear_ms")
    assert v |> element("#cfg-tool_deadline_ms") |> render() =~ ~s(data-source="topic")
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

  test "topic settings: the access approval select shows the mode and sends a change", %{conn: conn} do
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t1"})
    assert html =~ ~r/value="manager_all"\s+selected/
    v |> element("#approval-mode-form") |> render_change(%{"mode" => "human_all"})
    assert_received {:settings, "t1", %{"approval_mode" => "human_all"}}
  end

  test "topic settings: build specs go to the manager by default, and the switch turns that off", %{conn: conn} do
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t1"})
    assert html =~ ~s(id="sw-specs_to_manager")
    v |> element("#sw-specs_to_manager") |> render_click()
    assert_received {:settings, "t1", %{"specs_to_manager" => false}}
  end

  test "option C: approve and remove project roots; the jcode topic shows its seed suggestion", %{conn: conn} do
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t1"})
    assert html =~ "Project roots"
    v |> element("#roots-form") |> render_submit(%{"path" => "/groups/x/projects/pi/foo"})
    assert_received {:roots, "t1", [%{"path" => "/groups/x/projects/pi/foo", "by" => "human", "at" => _}]}
    assert v |> element("#roots-form") |> render_submit(%{"path" => "/tmp"}) =~ "too wide"
    refute_received {:roots, _, _}

    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t2"})
    j = "/groups/karashchuk/home/karashchukl/projects/pi/jcode"
    assert html =~ j and html =~ "Approve /groups/karashchuk/home/karashchukl/projects/pi/polianka-elixir"
    refute html =~ "Approve " <> j <> "<"
    v |> element("#root-rm-#{:erlang.phash2(j)}") |> render_click()
    assert_received {:roots, "t2", []}
    p = "/groups/karashchuk/home/karashchukl/projects/pi/polianka"
    v |> element("#root-add-#{:erlang.phash2(p)}") |> render_click()
    assert_received {:roots, "t2", [%{"path" => ^j}, %{"path" => ^p}]}
  end

  test "Actions.set_project_roots validates every path" do
    assert {:error, {:bad_arg, _}} = PoliankaWeb.Actions.set_project_roots("t1", [%{"path" => "/tmp"}])
    assert {:error, {:bad_arg, _}} = PoliankaWeb.Actions.set_project_roots("t1", ["x"])
  end

  test "59: topic settings delegation: start with opt-ins, show current, stop", %{conn: conn} do
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t1"})
    assert html =~ "Manager decides routine cards" and html =~ "Off"
    v |> element("#dg-form") |> render_submit(%{"hours" => "72", "spec" => "on"})
    assert_received {:delegation, "t1", %{"classes" => classes, "until" => until}}
    assert classes == ~w(access upload publish data_delete build_spec)
    {:ok, t, _} = DateTime.from_iso8601(until)
    assert_in_delta DateTime.diff(t, DateTime.utc_now()), 72 * 3600, 60
    assert v |> element("#dg-form") |> render_submit(%{"hours" => "999"}) =~ "hours must be 1..168"

    set = %{"delegation" => PoliankaWeb.TopicSettingsLive.delegation_patch(24, false, true)}
    assert %{extra: ["deploy"]} = PoliankaWeb.TopicSettingsLive.delegation_current(set)

    assert PoliankaWeb.TopicSettingsLive.delegation_current(%{"delegation" => %{"until" => "2000-01-01T00:00:00Z"}}) ==
             nil

    assert PoliankaWeb.TopicSettingsLive.delegation_current(%{"delegation" => nil}) == nil
  end

  test "topic settings: manager runs actions without a tap (24 h / 7 d / until revoked), chip with Revoke", %{
    conn: conn
  } do
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t1"})
    assert html =~ "Manager runs actions without a tap" and html =~ "Off: every action waits for your tap"
    refute html =~ "unsup-24h"
    v |> element("#unsup-topic") |> render_click()
    assert_received {:allow_all, "t1", "topic"}

    future = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
    past = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()

    rows = [
      %{
        "policy_id" => "L_a",
        "d12_class" => "topic_action",
        "scope" => %{"actions" => ["*"]},
        "state" => "open",
        "expires_at" => future,
        "created_at" => "2026-11-22T10:00:00Z"
      },
      %{
        "policy_id" => "L_old",
        "d12_class" => "topic_action",
        "scope" => %{"actions" => ["*"]},
        "state" => "open",
        "expires_at" => past,
        "created_at" => "2026-11-21T10:00:00Z"
      },
      %{
        "policy_id" => "L_rev",
        "d12_class" => "topic_action",
        "scope" => %{"actions" => ["*"]},
        "state" => "revoked",
        "expires_at" => nil,
        "created_at" => "2026-11-20T10:00:00Z"
      },
      %{
        "policy_id" => "L_one",
        "d12_class" => "topic_action",
        "scope" => %{"actions" => ["deploy"]},
        "state" => "open",
        "expires_at" => nil,
        "created_at" => "2026-11-19T10:00:00Z"
      },
      %{
        "policy_id" => "L_up",
        "d12_class" => "upload",
        "scope" => %{"actions" => ["*"]},
        "state" => "open",
        "expires_at" => nil,
        "created_at" => "2026-11-18T10:00:00Z"
      }
    ]

    # no expiry: the old grant with a past expires_at stays in force (migration keeps approvals)
    assert [%{policy: "L_a"}, %{policy: "L_old"}] = PoliankaWeb.TopicSettingsLive.unsupervised(rows)

    Application.put_env(:polianka, :pages_test_grants, rows)
    on_exit(fn -> Application.delete_env(:polianka, :pages_test_grants) end)
    {:ok, v2, html2} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t1"})

    assert html2 =~ ~s(id="unsup-L_a") and html2 =~ ~s(id="unsup-L_old") and not (html2 =~ "unsup-L_one") and
             not (html2 =~ "Off: every action")

    v2 |> element("#unsup-stop-L_a") |> render_click()
    assert_received {:revoke, "L_a", [topic: "t1"]}
  end

  test "topic settings: one Access panel lists roots and grants with Revoke, no expiry", %{conn: conn} do
    Application.put_env(:polianka, :pages_test_grants, [
      %{
        "policy_id" => "L_j",
        "d12_class" => "jobs",
        "scope" => %{"pattern" => "login2: bsub bjobs"},
        "state" => "open",
        "created_at" => "2026-11-22T10:00:00Z",
        "created_by" => "human"
      }
    ])

    on_exit(fn -> Application.delete_env(:polianka, :pages_test_grants) end)
    {:ok, v, html} = live_isolated(conn, PoliankaWeb.TopicSettingsLive, session: %{"tid" => "t2"})
    assert html =~ "Access for this topic" and html =~ "login2: bsub bjobs" and html =~ "cluster jobs"
    assert html =~ "projects/pi/jcode/**"
    refute html =~ "until 20"
    j = "/groups/karashchuk/home/karashchukl/projects/pi/jcode"
    v |> element(~s(#access-list button[phx-value-kind="root"][phx-value-id="#{j}"])) |> render_click()
    assert_received {:roots, "t2", []}
    v |> element(~s(#access-list button[phx-value-kind="grant"][phx-value-id="L_j"])) |> render_click()
    assert_received {:revoke, "L_j", [topic: "t2"]}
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
    for p <- ~w(/settings /archive /r/:rid /t/:tid/settings), do: assert(p in paths)
  end
end
