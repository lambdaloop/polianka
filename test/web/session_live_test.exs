defmodule PoliankaWeb.SessionLiveTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias PoliankaWeb.SessionLive.Components
  alias PoliankaWeb.SessionLive.LiveText
  @endpoint PoliankaWeb.Endpoint

  defmodule StubRead do
    def node("n1"),
      do:
        {:ok,
         %{
           id: "n1",
           name: "worker-a",
           status: :persistent_term.get({__MODULE__, :status}, "idle"),
           model: "claude-opus",
           thinking: "high",
           topic: "t1",
           topic_name: "Topic One"
         }}

    def node("n2"),
      do:
        {:ok,
         %{
           id: "n2",
           name: "worker-b",
           status: "idle",
           model: "claude-opus",
           thinking: "high",
           topic: "t1",
           topic_name: "Topic One"
         }}

    def node("nr"),
      do:
        {:ok,
         %{
           id: "nr",
           name: "manager",
           status: "idle",
           is_root: true,
           model: "claude-opus",
           thinking: "high",
           topic: "t1",
           topic_name: "Topic One"
         }}

    def node(_), do: {:error, :not_found}

    def transcript("n1", opts) do
      # a busy hub: the next transcript read fails, as when Data.read times out
      if :persistent_term.get({__MODULE__, :fail_once}, false) do
        :persistent_term.erase({__MODULE__, :fail_once})
        {:error, :timeout}
      else
        transcript_n1(opts)
      end
    end

    def transcript("nr", _opts), do: {:ok, %{entries: [], cursor: nil}}

    def transcript("n2", _opts),
      do: {:ok, %{entries: [%{entry_id: "9", kind: "user", text: "second session text"}], cursor: nil}}

    defp transcript_n1(opts) do
      case opts[:before] do
        nil ->
          extra = :persistent_term.get({__MODULE__, :extra}, [])

          {:ok,
           %{
             entries:
               [
                 %{entry_id: "3", kind: "user", text: "hello there"},
                 %{entry_id: "4", kind: "assistant_text", text: "hi back"}
               ] ++ extra,
             cursor: "c3"
           }}

        "c3" ->
          {:ok,
           %{
             entries: [
               %{entry_id: "1", kind: "user", text: "very first"},
               %{entry_id: "2", kind: "tool_call", text: "", tool: %{name: "bash", call_id: "x", args_summary: "ls"}}
             ],
             cursor: nil
           }}
      end
    end

    def open_asks("n2"), do: {:ok, []}
    def open_asks("nr"), do: {:ok, []}
    def open_asks("n1"), do: {:ok, [%{id: "a1", takeaway: "Pick a db", status: "open", options: ["sqlite", "pg"]}]}
    def models(_), do: {:ok, %{models: [], current: "claude-opus", effort: "high"}}

    def spawn_task("n1"),
      do: %{
        "task" => "## Task\nGoal: port the parser to Rust.\nKeep the old API.\n\nMore detail here.",
        "done_when" => ["tests pass", "bench ok", "docs", "ci green"],
        "access" => %{"cwd" => "repo", "write" => ["repo/**"], "commit" => true, "network" => "off"},
        "mode" => "build",
        "title" => "Parser port"
      }

    def spawn_task(_), do: nil
    def commands(_), do: {:ok, :persistent_term.get({__MODULE__, :cmds}, [])}

    def message_status(_nid, opts) do
      rows = :persistent_term.get({__MODULE__, :ms}, [])
      {:ok, if(ids = opts[:ids], do: Enum.filter(rows, &(&1["cmd_id"] in ids)), else: rows)}
    end
  end

  defmodule StubActions do
    def send(nid, text, opts) do
      send(:persistent_term.get(:sl_test_pid), {:act, :send, nid, text, opts})

      # a slow acknowledgement: jcode writes the user row first, then answers after the delay
      if slow = :persistent_term.get({__MODULE__, :slow_ack_ms}, nil) do
        ts = DateTime.utc_now() |> DateTime.to_iso8601()
        :persistent_term.put({StubRead, :extra}, [%{entry_id: "slow1", kind: "user", text: text, ts: ts}])
        Process.sleep(slow)
      end

      if text == "boom", do: {:error, :unavailable}, else: {:ok, "c1"}
    end

    def abort(nid),
      do:
        (
          send(:persistent_term.get(:sl_test_pid), {:act, :abort, nid})
          if :persistent_term.get({StubRead, :abort_fail}, false), do: {:error, :unavailable}, else: {:ok, "c2"}
        )

    def clear_queue(nid),
      do:
        (
          send(:persistent_term.get(:sl_test_pid), {:act, :clear_queue, nid})
          {:ok, "c5"}
        )

    def send_now(nid),
      do:
        (
          send(:persistent_term.get(:sl_test_pid), {:act, :send_now, nid})
          {:ok, "c6"}
        )

    def allow_all_actions(tid, w, opts),
      do:
        (
          send(:persistent_term.get(:sl_test_pid), {:act, :allow_all_actions, tid, w, opts})
          {:ok, "c4"}
        )

    def answer_ask(id, ans, opts),
      do:
        (
          send(:persistent_term.get(:sl_test_pid), {:act, :answer, id, ans, opts})

          case ans do
            "boom" -> {:error, {:bad_arg, "answers: required"}}
            "slow" -> {:error, :still_running}
            _ -> {:ok, "c3"}
          end
        )
  end

  # the view handles `:events` asynchronously and the stub read is global: wait until this batch was
  # handled (render is a call into the view, queued behind the message) before the next stub change
  defp push_events(lv, evs) do
    send(lv.pid, {:events, evs})
    _ = render(lv)
    :ok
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
    :persistent_term.put(:sl_test_pid, self())
    :persistent_term.put({StubRead, :status}, "idle")
    :persistent_term.put({StubRead, :extra}, [])
    for k <- [:ms, :ms_evs], do: :persistent_term.erase({StubRead, k})
    await_live_text_bus()
    end_live_text("n1")
    {:ok, conn: build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})}
  end

  # LiveText is one global server. A page that streamed deltas leaves its text in the table for a grace
  # period after it exits, and the next page for the node would replay it, so its first chunk (offset 0)
  # would look already shown and be dropped. turn_done ends that stream; :sys.get_state waits for it.
  defp end_live_text(nid) do
    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:" <> nid, {:stream, nid, %{"ev" => "turn_done"}})
    if srv = Process.whereis(PoliankaWeb.SessionLive.LiveText), do: :sys.get_state(srv)
    :ok
  end

  # LiveText keeps the topics it subscribed to, but a PubSub started by another test module has none of them.
  # LiveText re-subscribes on a 200 ms retry, and a broadcast sent before that is lost: wait until every topic is back.
  defp await_live_text_bus do
    Polianka.TestWait.until(fn ->
      case Process.whereis(PoliankaWeb.SessionLive.LiveText) do
        nil -> true
        lt -> lt |> :sys.get_state() |> Map.get(:subs) |> Map.keys() |> Enum.all?(&on_bus?(lt, &1))
      end
    end)
  end

  defp on_bus?(lt, topic) do
    Process.whereis(Polianka.PubSub) != nil and
      Enum.any?(Registry.lookup(Polianka.PubSub, topic), fn {pid, _} -> pid == lt end)
  end

  defp live_text_has?(nid, s) do
    case LiveText.get(nid) do
      {t, _} -> t =~ s
      _ -> false
    end
  end

  test "needs a login" do
    assert {:error, {:redirect, %{to: "/login"}}} = live(build_conn() |> Plug.Test.init_test_session(%{}), "/n/n1")
  end

  test "renders the hub structure, transcript, ask card; loads older", %{conn: conn} do
    {:ok, lv, html} = live(conn, "/n/n1")
    assert html =~ ~s(class="shead") and html =~ "worker-a" and html =~ "Topic One"
    assert html =~ "hello there" and html =~ "hi back" and html =~ "Pick a db"
    assert html =~ ~s(phx-hook="Draft") and html =~ ~s(data-draft="draft:n1")
    refute html =~ "very first"
    html = lv |> element(".tx-more button") |> render_click()
    assert html =~ "very first" and html =~ "bash"
    refute has_element?(lv, ".tx-more")
    # older entries go above
    [a, b] = Enum.map(["very first", "hello there"], &(:binary.match(html, &1) |> elem(0)))
    assert a < b
  end

  test "the session's task sits at the top of the chat, collapsed, with the full text inside", %{conn: conn} do
    {:ok, lv, html} = live(conn, "/n/n1")
    assert has_element?(lv, "details.tcard#tcard-n1:not([open])")
    sum = lv |> element("#tcard-n1 summary") |> render()
    assert sum =~ "Parser port" and sum =~ "from Lili" and sum =~ "port the parser to Rust."
    assert sum =~ "tests pass" and sum =~ "+1 more" and not (sum =~ "ci green")
    assert sum =~ "writes: repo/**" and sum =~ "commits"
    body = lv |> element("#tcard-n1 .tc-body") |> render()
    assert body =~ "More detail here." and body =~ "ci green" and body =~ "build"
    # above the transcript
    assert elem(:binary.match(html, "tcard-n1"), 0) < elem(:binary.match(html, "hello there"), 0)
    {:ok, lv2, _} = live(conn, "/n/n2")
    refute has_element?(lv2, ".tcard")
  end

  test "patching to another session swaps the transcript in place", %{conn: conn} do
    {:ok, lv, html} = live(conn, "/n/n1")
    assert html =~ "hello there"
    html = lv |> render_patch("/n/n2")
    assert html =~ "worker-b" and html =~ "second session text"
    refute html =~ "hello there" or html =~ "Pick a db"
    html = lv |> render_patch("/n/n1")
    assert html =~ "hello there" and html =~ "Pick a db"
    refute html =~ "second session text"
  end

  test "send with idem key shows a pending bubble until the entry arrives", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "do it"}) |> render_submit(%{"as" => "send", "idem" => "k-1"})
    assert_receive {:act, :send, "n1", "do it", [mode: :send, idem_key: "k-1"]}
    assert_push_event(lv, "sent", %{nid: "n1", idem: "k-1"})
    assert has_element?(lv, "#e-pend-k-1")
    # delivered as soon as the runtime has it (input.delivered), before any turn or token
    ms_at("c1", "prompt")
    push_events(lv, [%{"type" => "input.delivered", "node" => "n1", "payload" => %{"cmd" => "c1", "how" => "prompt"}}])
    assert has_element?(lv, "#e-pend-k-1.pend-delivered", "delivered")
    # the same idem again (retry) is not a second command
    lv |> form("#composer-n1", %{"text" => "do it"}) |> render_submit(%{"as" => "send", "idem" => "k-1"})
    refute_receive {:act, :send, _, _, _}, 50
    :persistent_term.put({StubRead, :extra}, [%{entry_id: "5", kind: "user", text: "do it"}])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    # the stored row replaces the bubble: one message, shown once, under the row's own id
    refute has_element?(lv, "#e-pend-k-1")
    assert has_element?(lv, "#e-5.entry.user", "do it")
    refute render(lv) =~ "sending…"
  end

  test "bubble states: queued while busy, read once the turn takes it, the same states after a reload", %{conn: conn} do
    on_exit(fn ->
      :persistent_term.erase({StubRead, :cmds})
      :persistent_term.erase({StubRead, :extra})
    end)

    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "wait for me"}) |> render_submit(%{"as" => "send", "idem" => "k-q"})
    ms_at("c1", "queued")
    push_events(lv, [%{"type" => "input.delivered", "node" => "n1", "payload" => %{"cmd" => "c1", "how" => "queued"}}])
    assert has_element?(lv, "#e-pend-k-q.pend-queued", "queued")
    :persistent_term.put({StubRead, :extra}, [%{entry_id: "6", kind: "user", text: "wait for me"}])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    assert has_element?(lv, "#e-6.entry.user", "read")
    refute has_element?(lv, "#e-pend-k-q")
    # reload: the browser hands back its unseen sends; their hub commands say where each one is
    :persistent_term.put({StubRead, :cmds}, [
      %{"id" => "c7", "idem_key" => "r-q", "delivered" => %{"how" => "queued"}},
      %{"id" => "c8", "idem_key" => "r-d", "delivered" => %{"how" => "prompt"}},
      %{"id" => "c9", "idem_key" => "r-f", "status" => "failed"}
    ])

    ms_at("c7", "queued")
    ms_at("c8", "prompt")
    ms_at("c9", :failed)
    {:ok, lv2, _} = live(conn, "/n/n1")

    render_hook(lv2, "restore_pending", %{
      "items" => for(i <- ~w(r-q r-d r-f r-x), do: %{"idem" => i, "text" => "m " <> i})
    })

    assert has_element?(lv2, "#e-pend-r-q.pend-queued")
    # delivered: its row comes with the transcript, a bubble at the bottom would repeat it
    refute has_element?(lv2, "#e-pend-r-d")
    assert has_element?(lv2, "#e-pend-r-f.pend-failed", "Resend")
    # never reached the hub: not sent, with Resend
    assert has_element?(lv2, "#e-pend-r-x.pend-failed", "Resend")
  end

  test "across a hot-reload: queued (restarting), then read once the marked row lands, ack lost or not", %{conn: conn} do
    on_exit(fn ->
      :persistent_term.erase({StubRead, :cmds})
      :persistent_term.erase({StubRead, :extra})
    end)

    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "during reload"}) |> render_submit(%{"as" => "send", "idem" => "k-h"})
    ms_at("c1", "restarting")

    push_events(lv, [
      %{"type" => "input.delivered", "node" => "n1", "payload" => %{"cmd" => "c1", "how" => "restarting"}}
    ])

    assert has_element?(lv, "#e-pend-k-h.pend-restarting", "session restarting")
    # the LiveView process dies with the reload; the new page restores the bubble from the browser
    :persistent_term.put({StubRead, :cmds}, [
      %{"id" => "c1", "idem_key" => "k-h", "delivered" => %{"how" => "restarting"}}
    ])

    {:ok, lv2, _} = live(conn, "/n/n1")
    render_hook(lv2, "restore_pending", %{"items" => [%{"idem" => "k-h", "text" => "during reload"}]})
    assert has_element?(lv2, "#e-pend-k-h.pend-restarting")
    # the session comes back and its turn takes the message (row carries Lili's header); no ack event needed
    :persistent_term.put({StubRead, :extra}, [
      %{entry_id: "7", kind: "user", text: "[Lili · 2026-11-23 21:59Z] during reload"}
    ])

    send(lv2.pid, {:events, [%{node: "n1", kind: "entry"}]})
    refute has_element?(lv2, "#e-pend-k-h")
    assert has_element?(lv2, "#e-7.entry.user", "read")
  end

  # Lili 2026-11-24 21:35Z: after a reload, old messages came back at the bottom ("· read"), out of order.
  # The browser still held sends whose "done" it never got; restored, they adopted rows already on the page.
  test "after a reload, old sends the browser restores never reappear at the bottom", %{conn: conn} do
    on_exit(fn -> for k <- [:cmds, :extra, :fail_once], do: :persistent_term.erase({StubRead, k}) end)
    ts = fn s -> DateTime.utc_now() |> DateTime.add(s) |> DateTime.to_iso8601() end

    old = [
      %{entry_id: "u1", kind: "user", text: "awesome", ts: ts.(-1100)},
      %{entry_id: "a1", kind: "assistant_text", text: "ok 1", ts: ts.(-1090)},
      %{entry_id: "u2", kind: "user", text: "okay mark stuff done", ts: ts.(-900)},
      %{entry_id: "a2", kind: "assistant_text", text: "ok 2", ts: ts.(-890)},
      %{entry_id: "u3", kind: "user", text: "token usage?", ts: ts.(-20)}
    ]

    :persistent_term.put({StubRead, :extra}, old)
    items = [%{"idem" => "k-1", "text" => "awesome"}, %{"idem" => "k-2", "text" => "okay mark stuff done"}]

    once_in_order = fn lv ->
      html = render(lv)

      for t <- ["awesome", "okay mark stuff done", "token usage?"],
          do: assert(length(String.split(html, ">" <> t <> "<")) == 2, t)

      idx = for id <- ~w(e-u1 e-a1 e-u2 e-a2 e-u3), do: :binary.match(html, ~s(id="#{id}")) |> elem(0)
      assert idx == Enum.sort(idx)
      refute has_element?(lv, ".pend")
    end

    # 1: the hub delivered both, and the transcript read on restore timed out
    :persistent_term.put({StubRead, :cmds}, [
      %{"id" => "c1", "idem_key" => "k-1", "delivered" => %{"how" => "prompt"}},
      %{"id" => "c2", "idem_key" => "k-2", "delivered" => %{"how" => "prompt"}}
    ])

    ms_at("c1", "prompt")
    ms_at("c2", "prompt")
    {:ok, lv, _} = live(conn, "/n/n1")
    :persistent_term.put({StubRead, :fail_once}, true)
    render_hook(lv, "restore_pending", %{"items" => items})
    assert_push_event(lv, "pend_done", %{idems: ["k-1", "k-2"]})
    push_events(lv, [%{node: "n1", kind: "entry"}])
    once_in_order.(lv)

    # 2: no command found either (not sent bubbles); the next refresh re-reads the page with the old rows
    :persistent_term.put({StubRead, :cmds}, [])
    :persistent_term.erase({StubRead, :ms})
    {:ok, lv2, _} = live(conn, "/n/n1")
    :persistent_term.put({StubRead, :fail_once}, true)
    render_hook(lv2, "restore_pending", %{"items" => items})
    assert has_element?(lv2, "#e-pend-k-1.pend-failed")
    send(lv2.pid, {:events, [%{node: "n1", kind: "entry"}]})
    once_in_order.(lv2)

    # 3: a reconnect replays the restore on the same page: still once
    render_hook(lv2, "restore_pending", %{"items" => items})
    send(lv2.pid, {:events, [%{node: "n1", kind: "entry"}]})
    once_in_order.(lv2)
  end

  test "a message the edge took but could not confirm yet shows queued, not failed or sending", %{conn: conn} do
    on_exit(fn -> :persistent_term.erase({StubRead, :cmds}) end)

    :persistent_term.put({StubRead, :cmds}, [
      %{"id" => "c9", "idem_key" => "k-q", "status" => "ok", "data" => %{"accepted" => true, "queued" => true}}
    ])

    ms_at("c9", {:accepted, "queued"})
    {:ok, lv, _} = live(conn, "/n/n1")
    render_hook(lv, "restore_pending", %{"items" => [%{"idem" => "k-q", "text" => "busy send"}]})
    assert has_element?(lv, "#e-pend-k-q.pend-queued")
    refute has_element?(lv, "#e-pend-k-q.pend-failed")
  end

  # Lili 00:10-00:15Z: a steer sent during a 7-min tool call read "not confirmed" with Resend, though the edge
  # had accepted it at once. An accepted command leaves the hub's open queue, so the bubble lost its command.
  test "a steer sent during a long tool call reads queued until jcode injects it, then delivered and read", %{
    conn: conn
  } do
    on_exit(fn -> for k <- [:cmds, :extra], do: :persistent_term.erase({StubRead, k}) end)
    started = DateTime.utc_now() |> DateTime.add(-200) |> DateTime.to_iso8601()

    running = [
      %{
        entry_id: "t9",
        kind: "tool_call",
        text: "",
        ts: started,
        tool: %{name: "bash", call_id: "run-1", args_summary: "sleep 420"},
        body: %{tool: %{call_id: "run-1"}}
      }
    ]

    result = %{entry_id: "t10", kind: "tool_result", text: "ok", body: %{tool: %{call_id: "run-1"}}}
    :persistent_term.put({StubRead, :extra}, running)
    {:ok, lv, _} = live(conn, "/n/n1")
    # the tool call shows as a running row from its start, with a live elapsed counter
    assert has_element?(lv, "details.entry.tool.running")
    assert has_element?(lv, "details.entry.tool.running [phx-hook=ToolElapsed][data-since]")

    lv |> form("#composer-n1", %{"text" => "steer me"}) |> render_submit(%{"as" => "send", "idem" => "k-long"})
    assert_receive {:act, :send, "n1", "steer me", _}
    # the edge accepted it at once: the command is ok at the hub, jcode has not injected it yet
    :persistent_term.put({StubRead, :cmds}, [%{"id" => "c1", "idem_key" => "k-long", "status" => "ok"}])
    ms_at("c1", {:accepted, "queued"})
    send(lv.pid, {:pend_check, "n1", "k-long"})
    assert has_element?(lv, "#e-pend-k-long.pend-queued", "waiting for the agent's tool call to finish")
    refute render(lv) =~ "not confirmed"
    refute has_element?(lv, "#e-pend-k-long .pend-acts")
    # still queued on the next check, while the tool call runs on
    send(lv.pid, {:pend_check, "n1", "k-long"})
    assert has_element?(lv, "#e-pend-k-long.pend-queued")

    # the tool call ends: its row closes
    :persistent_term.put({StubRead, :extra}, running ++ [result])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    refute has_element?(lv, "details.entry.tool.running")
    assert has_element?(lv, "details.entry.tool.ok")

    # jcode injects the steer: delivered, then read once its row lands in the transcript
    :persistent_term.put({StubRead, :cmds}, [
      %{"id" => "c1", "idem_key" => "k-long", "status" => "ok", "delivered" => %{"how" => "steer"}}
    ])

    ms_at("c1", "steer")
    push_events(lv, [%{"type" => "input.delivered", "node" => "n1", "payload" => %{"cmd" => "c1", "how" => "steer"}}])
    assert has_element?(lv, "#e-pend-k-long.pend-delivered", "delivered")
    :persistent_term.put({StubRead, :extra}, running ++ [result, %{entry_id: "11", kind: "user", text: "steer me"}])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    assert has_element?(lv, "#e-11.entry.user", "read")
    refute has_element?(lv, "#e-pend-k-long")
    refute render(lv) =~ "not confirmed"
  end

  # I11 (spec 11): a live tool frame renders the row at once; the durable entry with the same id replaces it in place
  test "a live tool frame shows the row at once and the durable entry replaces it, never duplicating", %{conn: conn} do
    on_exit(fn -> :persistent_term.erase({StubRead, :extra}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    refute has_element?(lv, "details.entry.tool")

    send(
      lv.pid,
      {:stream, "n1", %{"ev" => "tool_start", "call_id" => "lc1", "name" => "bash", "input" => %{"command" => "ls"}}}
    )

    _ = render(lv)
    assert has_element?(lv, "details.entry.tool.running")
    assert length(Regex.scan(~r/id="e-tc_lc1"/, render(lv))) == 1, "one row for the live call"

    # the durable event lands: the stored row (numeric ord) carries the same entry id
    tool = %{name: "bash", call_id: "lc1", args_summary: "ls"}
    stored = %{entry_id: "tc:lc1", ord: 11, kind: "tool_call", text: "", tool: tool, body: %{tool: %{call_id: "lc1"}}}
    :persistent_term.put({StubRead, :extra}, [stored])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    html = render(lv)
    assert length(Regex.scan(~r/id="e-tc_lc1"/, html)) == 1, "the durable row replaced the live one in place"
    assert length(Regex.scan(~r/<details[^>]*class="[^"]*entry tool/, html)) == 1
  end

  test "sending the same text again: one bubble, the earlier identical row is not taken for it", %{conn: conn} do
    on_exit(fn -> :persistent_term.erase({StubRead, :extra}) end)
    old = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()
    :persistent_term.put({StubRead, :extra}, [%{entry_id: "8", kind: "user", text: "hello", ts: old}])
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "hello"}) |> render_submit(%{"as" => "send", "idem" => "k-hh"})
    push_events(lv, [%{node: "n1", kind: "entry"}])
    assert has_element?(lv, "#e-pend-k-hh.pend")
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    :persistent_term.put({StubRead, :extra}, [
      %{entry_id: "8", kind: "user", text: "hello", ts: old},
      %{entry_id: "9", kind: "user", text: "[Lili · 2026-11-23 22:02Z]\nhello", ts: now}
    ])

    push_events(lv, [%{node: "n1", kind: "entry"}])
    assert has_element?(lv, "#e-8") and has_element?(lv, "#e-9.entry.user")
    refute has_element?(lv, ".pend")
  end

  test "a row written while the send is acknowledged still clears its bubble", %{conn: conn} do
    Polianka.Config.put_test(:pend_row_slack_ms, 50)
    :persistent_term.put({StubActions, :slow_ack_ms}, 300)

    on_exit(fn ->
      :persistent_term.erase({StubActions, :slow_ack_ms})
      :persistent_term.erase({StubRead, :extra})
      Polianka.Config.delete_test(:pend_row_slack_ms)
    end)

    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "slow ack"}) |> render_submit(%{"as" => "send", "idem" => "k-slow"})
    push_events(lv, [%{node: "n1", kind: "entry"}])
    refute has_element?(lv, ".pend"), "the bubble stayed beside the row written during the ack"
    assert has_element?(lv, ".entry.user", "slow ack")
  end

  test "a stored row with the bubble's command id takes the bubble, though its clock and text differ", %{conn: conn} do
    on_exit(fn -> :persistent_term.erase({StubRead, :extra}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "by command"}) |> render_submit(%{"as" => "send", "idem" => "k-cmd"})
    assert has_element?(lv, "#e-pend-k-cmd.pend")

    # jcode's row for the send: a resend's wire id (c1~2), stamped by a clock a minute behind the hub's
    ts = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()

    row = %{
      entry_id: "u:evt-9",
      kind: "user",
      role: "user",
      ts: ts,
      body: %{"text" => "by command", "src" => "native", "actor" => "lili", "cmd_id" => "c1~2"}
    }

    :persistent_term.put({StubRead, :extra}, [row])
    push_events(lv, [%{node: "n1", kind: "entry"}])

    refute has_element?(lv, ".pend"), "the bubble stayed beside the stored row with the same command id"
    assert has_element?(lv, ".entry.user", "by command")
  end

  test "a message whose row follows a tool row in the same stretch shows as one bubble", %{conn: conn} do
    on_exit(fn -> :persistent_term.erase({StubRead, :extra}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "busy one"}) |> render_submit(%{"as" => "send", "idem" => "k-bz"})
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    tool = %{
      entry_id: "tb1",
      ord: 1,
      kind: "tool_call",
      text: "",
      ts: now,
      tool: %{name: "bash", call_id: "b1", args_summary: "ls"},
      body: %{tool: %{call_id: "b1"}}
    }

    :persistent_term.put({StubRead, :extra}, [tool, %{entry_id: "ub1", kind: "user", text: "busy one", ts: now}])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    refute has_element?(lv, ".pend"), "the bubble stayed beside the stored row"
    assert has_element?(lv, ".entry.user", "busy one")
  end

  test "a message whose stored text has CRLF line ends clears its bubble", %{conn: conn} do
    on_exit(fn -> :persistent_term.erase({StubRead, :extra}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "line a\nline b"}) |> render_submit(%{"as" => "send", "idem" => "k-cr"})
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    :persistent_term.put({StubRead, :extra}, [%{entry_id: "c1", kind: "user", text: "line a\r\nline b", ts: now}])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    refute has_element?(lv, ".pend"), "the bubble stayed beside the stored row"
  end

  test "a steer whose row lands before a reply and a note row shows as one bubble", %{conn: conn} do
    on_exit(fn -> for k <- [:cmds, :extra], do: :persistent_term.erase({StubRead, k}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "steer me"}) |> render_submit(%{"as" => "send", "idem" => "k-s"})
    assert_receive {:act, :send, "n1", "steer me", _}
    :persistent_term.put({StubRead, :cmds}, [%{"id" => "c1", "idem_key" => "k-s", "status" => "ok"}])
    send(lv.pid, {:pend_check, "n1", "k-s"})
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    user = %{entry_id: "11", kind: "user", text: "steer me", ts: now}
    :persistent_term.put({StubRead, :extra}, [user])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    assert has_element?(lv, "#e-11.entry.user")
    refute has_element?(lv, "#e-pend-k-s")
    # the agent's reply and an edit note row land after the steer
    reply = %{entry_id: "12", kind: "assistant_text", text: "ok", ts: now}
    note = %{entry_id: "13", kind: "tool_result", text: "", ts: now, body: %{tool: %{name: "edit", call_id: "e1"}}}
    :persistent_term.put({StubRead, :extra}, [user, reply, note])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    html = render(lv)
    assert length(Regex.scan(~r/steer me/, html)) == 1
    refute has_element?(lv, "#e-pend-k-s")
  end

  test "a steer row that lands after the reply and note shows once, at its own place", %{conn: conn} do
    on_exit(fn -> for k <- [:cmds, :extra], do: :persistent_term.erase({StubRead, k}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "steer late"}) |> render_submit(%{"as" => "send", "idem" => "k-l"})
    assert_receive {:act, :send, "n1", "steer late", _}
    :persistent_term.put({StubRead, :cmds}, [%{"id" => "c2", "idem_key" => "k-l", "status" => "ok"}])
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    reply = %{entry_id: "22", ord: 22, kind: "assistant_text", text: "reply to it", ts: now}

    note = %{
      entry_id: "23",
      ord: 23,
      kind: "tool_result",
      text: "",
      ts: now,
      body: %{tool: %{name: "edit", call_id: "e2"}}
    }

    :persistent_term.put({StubRead, :extra}, [reply, note])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    user = %{entry_id: "21", ord: 21, kind: "user", text: "steer late", ts: now}
    :persistent_term.put({StubRead, :extra}, [user, reply, note])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    html = render(lv)
    assert length(Regex.scan(~r/steer late/, html)) == 1
    # the row shows at its stored place (the bubble is gone), never under the old bubble
    assert has_element?(lv, "#e-21.entry.user")
    refute has_element?(lv, ".pend")
  end

  test "a steer marked delivered, then a reply, then its row landing late shows once", %{conn: conn} do
    on_exit(fn -> for k <- [:cmds, :extra], do: :persistent_term.erase({StubRead, k}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "steer dl"}) |> render_submit(%{"as" => "send", "idem" => "k-d"})
    assert_receive {:act, :send, "n1", "steer dl", _}
    push_events(lv, [%{"type" => "input.delivered", "node" => "n1", "payload" => %{"cmd" => "c1", "how" => "steer"}}])
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    reply = %{entry_id: "32", ord: 32, kind: "assistant_text", text: "reply dl", ts: now}

    note = %{
      entry_id: "33",
      ord: 33,
      kind: "tool_result",
      text: "",
      ts: now,
      body: %{tool: %{name: "edit", call_id: "e3"}}
    }

    :persistent_term.put({StubRead, :extra}, [reply, note])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    user = %{entry_id: "31", ord: 31, kind: "user", text: "steer dl", ts: now}
    :persistent_term.put({StubRead, :extra}, [user, reply, note])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    html = render(lv)
    assert length(Regex.scan(~r/steer dl/, html)) == 1
    assert has_element?(lv, ".entry.user", "steer dl")
    refute has_element?(lv, ".pend")
  end

  test "a steer injected after the agent already replied shows below that reply, as stored", %{conn: conn} do
    on_exit(fn -> for k <- [:cmds, :extra], do: :persistent_term.erase({StubRead, k}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "steer order"}) |> render_submit(%{"as" => "send", "idem" => "k-o"})
    assert_receive {:act, :send, "n1", "steer order", _}
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    # the agent keeps working before it takes the steer in: its rows come first, the steer row after them
    reply = %{entry_id: "42", ord: 42, kind: "assistant_text", text: "work in progress", ts: now}
    :persistent_term.put({StubRead, :extra}, [reply])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    user = %{entry_id: "43", ord: 43, kind: "user", text: "steer order", ts: now}
    :persistent_term.put({StubRead, :extra}, [reply, user])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    html = render(lv)
    assert length(Regex.scan(~r/steer order/, html)) == 1
    {r, _} = :binary.match(html, "work in progress")
    {u, _} = :binary.match(html, "steer order")
    assert r < u
    refute has_element?(lv, ".pend")
  end

  test "a row stored at the newest shown position lands above the row it pushed down, as a fresh load shows", %{
    conn: conn
  } do
    on_exit(fn -> for k <- [:cmds, :extra], do: :persistent_term.erase({StubRead, k}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    earlier = DateTime.utc_now() |> DateTime.add(-5, :second) |> DateTime.to_iso8601()
    reply = %{entry_id: "42", ord: 42, kind: "assistant_text", text: "reply after the tool", ts: now}
    :persistent_term.put({StubRead, :extra}, [reply])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    # a row written before the reply is stored at the reply's position (ord 42) and the reply moves to 43
    note = %{entry_id: "41", ord: 42, kind: "assistant_text", text: "note written before the reply", ts: earlier}
    :persistent_term.put({StubRead, :extra}, [note, %{reply | ord: 43}])
    push_events(lv, [%{node: "n1", kind: "entry"}])
    html = render(lv)
    assert length(Regex.scan(~r/note written before/, html)) == 1
    {n, _} = :binary.match(html, "note written before")
    {r, _} = :binary.match(html, "reply after the tool")
    assert n < r

    # the stored order, as a fresh load shows it
    {:ok, _fresh, fhtml} = live(conn, "/n/n1")
    {fn1, _} = :binary.match(fhtml, "note written before")
    {fr, _} = :binary.match(fhtml, "reply after the tool")
    assert fn1 < fr
  end

  test "a failed send tells the browser so the optimistic echo can be rolled back", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "boom"}) |> render_submit(%{"as" => "send", "idem" => "k-f"})
    assert_receive {:act, :send, "n1", "boom", _}
    assert_push_event(lv, "send_failed", %{nid: "n1", idem: "k-f"})
    refute has_element?(lv, "#e-pend-k-f")
    assert render(lv) =~ "Not sent"
  end

  test "working session: steer, follow-up and abort", %{conn: conn} do
    :persistent_term.put({StubRead, :status}, "working")
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "adjust"}) |> render_submit(%{"as" => "steer", "idem" => "k-2"})
    assert_receive {:act, :send, "n1", "adjust", [mode: :steer, idem_key: "k-2"]}
    lv |> form("#composer-n1", %{"text" => "later"}) |> render_submit(%{"as" => "follow_up", "idem" => "k-3"})
    assert_receive {:act, :send, "n1", "later", [mode: :follow_up, idem_key: "k-3"]}
    lv |> element("[data-stop]") |> render_click()
    assert_receive {:act, :abort, "n1"}
  end

  test "Stop shows Stopping at once and clears when the timer runs out", %{conn: conn} do
    :persistent_term.put({StubRead, :status}, "working")
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> element("[data-stop]") |> render_click()
    assert_receive {:act, :abort, "n1"}
    assert has_element?(lv, "[data-stop].stopping", "Stopping")
    send(lv.pid, {:stop_timeout, "n1"})
    refute has_element?(lv, "[data-stop].stopping")
    assert has_element?(lv, "[data-stop]", "■")
  end

  test "a failed Stop reverts the button and says so", %{conn: conn} do
    :persistent_term.put({StubRead, :status}, "working")
    :persistent_term.put({StubRead, :abort_fail}, true)
    on_exit(fn -> :persistent_term.erase({StubRead, :abort_fail}) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> element("[data-stop]") |> render_click()
    assert_receive {:act, :abort, "n1"}
    assert render_async(lv) =~ "Stop failed"
    assert has_element?(lv, "[data-stop]", "■")
    refute has_element?(lv, "[data-stop].stopping")
  end

  test "working composer: status line without key hints, Steer + After turn, queued bubble edits back or sends now", %{
    conn: conn
  } do
    :persistent_term.put({StubRead, :status}, "working")
    {:ok, lv, html} = live(conn, "/n/n1")
    assert html =~ ~s(id="cstat-n1") and html =~ "Working"
    refute html =~ "steers now"
    assert has_element?(lv, "[data-send]", "Steer") and has_element?(lv, "[data-later]", "After turn")
    refute html =~ "Follow-up" or html =~ "cachehit"
    lv |> form("#composer-n1", %{"text" => "later"}) |> render_submit(%{"as" => "follow_up", "idem" => "k-9"})
    assert_receive {:act, :send, "n1", "later", [mode: :follow_up, idem_key: "k-9"]}
    # the queued message is an After turn bubble at the end of the chat (the composer chip is gone)
    refute has_element?(lv, "#cqueue-n1")
    assert has_element?(lv, ".pend-after .pa-k", "After turn") and has_element?(lv, ".pend-after", "later")
    lv |> element(".pend-after button", "Send now") |> render_click()
    assert_receive {:act, :send_now, "n1"}
    lv |> element(".pend-after button", "Edit") |> render_click()
    assert_receive {:act, :clear_queue, "n1"}
    assert_push_event(lv, "edit_draft", %{nid: "n1", text: "later"})
    refute has_element?(lv, ".pend-after")
  end

  test "idle composer: no status line, one Send", %{conn: conn} do
    {:ok, lv, html} = live(conn, "/n/n1")
    refute html =~ ~s(id="cstat-n1")
    assert has_element?(lv, "[data-send]", "Send") and not has_element?(lv, "[data-later]")
  end

  test "manager chat header: Settings link and a 'manager may run actions without asking' grant (24 h / 7 d / until revoked)",
       %{conn: conn} do
    {:ok, lv, html} = live(conn, "/n/nr")
    assert html =~ ~s(href="/t/t1/settings") and html =~ "Manager may run actions without asking"
    assert html =~ ~s(id="menu-topic-settings")
    # the manager's Report is the topic report: it opens the topic Overview
    assert html =~ ~s(href="/t/t1/overview" id="sess-tab-ov")
    lv |> element("#unsup-hdr-7d") |> render_click()
    assert_receive {:act, :allow_all_actions, "t1", "7d", [idem_key: "unsup-" <> _]}
    lv |> element("#unsup-hdr-topic") |> render_click()
    assert_receive {:act, :allow_all_actions, "t1", "topic", _}
    # a worker session's page has no such control
    {:ok, _lv, html} = live(conn, "/n/n1")
    refute html =~ "unsup-menu"
  end

  test "empty send is refused, keeps draft", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    html = lv |> form("#composer-n1", %{"text" => "  "}) |> render_submit()
    assert html =~ "Nothing to send"
    refute_receive {:act, :send, _, _, _}, 20
  end

  test "ask card answers via Actions.answer_ask", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> element(~s(#ask-a1 button[phx-value-answer="pg"])) |> render_click()
    # the answer carries the page's node (and topic), else Read.ask can't find the ask
    assert_receive {:act, :answer, "a1", "pg", [{:idem_key, "ask:a1:" <> _}, {:node, "n1"} | _]}
    refute has_element?(lv, "#ask-a1 .opts")
  end

  test "live stream partial and unknown node", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:n1", {:stream, "n1", %{"ev" => "text_delta", "text" => "typing…"}})
    Polianka.TestWait.until(fn -> live_text_has?("n1", "typing…") end)
    Polianka.TestWait.until(fn -> render(lv) =~ "typing…" end)
    assert render(lv) =~ "typing…"
    {:ok, _lv, html} = live(conn, "/n/zzz")
    assert html =~ "No such session"
    # finish n1's text: LiveText is shared across tests, so an open row would leak into the next one
    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:n1", {:stream, "n1", %{"ev" => "text_done"}})
  end

  test "TS root stream frames show live text, and a finished message reloads the transcript", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    frame = fn ev -> %{"t" => "stream", "node" => "n1", "ev" => ev} end

    Phoenix.PubSub.broadcast(
      Polianka.PubSub,
      "stream:t1",
      {:ext_stream, "t1", frame.(%{"type" => "message_start", "role" => "assistant"})}
    )

    for d <- ["live ", "words"] do
      Phoenix.PubSub.broadcast(
        Polianka.PubSub,
        "stream:t1",
        {:ext_stream, "t1", frame.(%{"type" => "message_update", "delta" => %{"type" => "text_delta", "delta" => d}})}
      )
    end

    Phoenix.PubSub.broadcast(
      Polianka.PubSub,
      "stream:t1",
      {:ext_stream, "t1",
       %{
         "node" => "other",
         "ev" => %{"type" => "message_update", "delta" => %{"type" => "text_delta", "delta" => "NOT-MINE"}}
       }}
    )

    Polianka.TestWait.until(fn -> render(lv) =~ "live words" end)
    html = render(lv)
    assert html =~ "live words"
    refute html =~ "NOT-MINE"
    :persistent_term.put({StubRead, :extra}, [%{entry_id: "5", ord: 5, kind: "assistant_text", text: "final answer"}])
    Phoenix.PubSub.broadcast(Polianka.PubSub, "stream:t1", {:ext_stream, "t1", frame.(%{"type" => "message_end"})})
    Process.sleep(300)
    html = render(lv)
    assert html =~ "final answer"
    refute html =~ "live words"
  end

  test "live draft is replaced as soon as the committed message lands (no double message), native node: path", %{
    conn: conn
  } do
    :persistent_term.put({StubRead, :extra}, [%{entry_id: "4b", ord: 4, kind: "user", text: "q"}])
    {:ok, lv, _} = live(conn, "/n/n1")
    send(lv.pid, {:live, "n1", :chunk, "draft words"})
    assert render(lv) =~ "draft words"
    # a user entry landing mid-stream (steer) keeps the draft
    :persistent_term.put({StubRead, :extra}, [
      %{entry_id: "4b", ord: 4, kind: "user", text: "q"},
      %{entry_id: "5", ord: 5, kind: "user", text: "steer"}
    ])

    push_events(lv, [%{node: "n1"}])
    assert render(lv) =~ "draft words"
    # the final entry arrives before the stream's done: the draft goes at once
    :persistent_term.put({StubRead, :extra}, [
      %{entry_id: "5", ord: 5, kind: "user", text: "steer"},
      %{entry_id: "6", ord: 6, kind: "assistant_text", text: "committed reply"}
    ])

    push_events(lv, [%{node: "n1"}])
    html = render(lv)
    assert html =~ "committed reply"
    refute html =~ "draft words"
    # done after the entry: no lingering copy either
    send(lv.pid, {:live, "n1", :done})
    refute render(lv) =~ "draft words"
    # next message streams fresh and goes once its entry lands after done
    send(lv.pid, {:live, "n1", :chunk, "second"})
    assert render(lv) =~ "second"
    send(lv.pid, {:live, "n1", :done})

    :persistent_term.put({StubRead, :extra}, [
      %{entry_id: "6", ord: 6, kind: "assistant_text", text: "committed reply"},
      %{entry_id: "7", ord: 7, kind: "assistant_text", text: "second final"}
    ])

    push_events(lv, [%{node: "n1"}])
    html = render(lv)
    assert html =~ "second final"
    refute html =~ ~r/>\s*second\s*</
  end

  test "a second :done (text_done then turn_done) that loads the committed entry drops the draft at once", %{conn: conn} do
    :persistent_term.put({StubRead, :extra}, [%{entry_id: "4b", ord: 4, kind: "user", text: "q"}])
    {:ok, lv, _} = live(conn, "/n/n1")
    send(lv.pid, {:live, "n1", :chunk, 0, "streamed reply"})
    assert render(lv) =~ "streamed reply"
    # text_done: the entry is not stored yet, the draft stays
    send(lv.pid, {:live, "n1", :done})
    assert render(lv) =~ "streamed reply"
    # Native stores it, then turn_done/message_end gives a second :done (no node event in between)
    :persistent_term.put({StubRead, :extra}, [
      %{entry_id: "4b", ord: 4, kind: "user", text: "q"},
      %{entry_id: "5", ord: 5, kind: "assistant_text", text: "streamed reply"}
    ])

    send(lv.pid, {:live, "n1", :done})
    # the second :done reloads the transcript asynchronously: wait for it
    html =
      Enum.reduce_while(1..100, nil, fn _, _ ->
        h = render(lv)

        if h =~ ~r/id="live-n1"[^>]*hidden/ and length(Regex.scan(~r/streamed reply/, h)) == 1,
          do: {:halt, h},
          else:
            (
              Process.sleep(20)
              {:cont, h}
            )
      end)

    assert length(Regex.scan(~r/streamed reply/, html)) == 1
    assert html =~ ~r/id="live-n1"[^>]*hidden/
  end

  test "87: a send the hub never saw is not sent and gets Resend (same idem); restored items already in the transcript are dropped",
       %{conn: conn} do
    # the confirm check is driven by hand: a long timer keeps the state from changing under load
    Application.put_env(:polianka, :pend_confirm_ms, 60_000)
    on_exit(fn -> Application.delete_env(:polianka, :pend_confirm_ms) end)
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> form("#composer-n1", %{"text" => "lost msg"}) |> render_submit(%{"idem" => "k1"})
    assert_receive {:act, :send, "n1", "lost msg", [mode: :send, idem_key: "k1"]}
    assert has_element?(lv, "#e-pend-k1.pend-sending")
    send(lv.pid, {:pend_check, "n1", "k1"})
    assert has_element?(lv, "#e-pend-k1.pend-failed", "not sent")
    lv |> element("#e-pend-k1 button", "Resend") |> render_click()
    assert_receive {:act, :send, "n1", "lost msg", [mode: :send, idem_key: "k1"]}
    assert has_element?(lv, "#e-pend-k1.pend-sending")
    send(lv.pid, {:pend_check, "n1", "k1"})
    lv |> element("#e-pend-k1 button", "Discard") |> render_click()
    refute has_element?(lv, "#e-pend-k1")
    assert_push_event(lv, "pend_done", %{nid: "n1", idems: ["k1"]})

    render_hook(lv, "restore_pending", %{
      "items" => [%{"idem" => "r1", "text" => "hello there"}, %{"idem" => "r2", "text" => "never arrived"}]
    })

    refute has_element?(lv, "#e-pend-r1")
    assert has_element?(lv, "#e-pend-r2.pend-failed")
    assert_push_event(lv, "pend_done", %{idems: ["r1"]})
  end

  test "H3/130: live text replays on (re)connect and a quiet stream is flagged as stalled", %{conn: conn} do
    # a pinned clock holds the draft's age still: the draft starts at 1_000_000 ms and the stall threshold is 1000 ms
    Application.put_env(:polianka, :live_clock_ms, 1_000_000)
    Application.put_env(:polianka, :live_stall_ms, 1_000)

    on_exit(fn ->
      Application.delete_env(:polianka, :live_clock_ms)
      Application.delete_env(:polianka, :live_stall_ms)
    end)

    {:ok, lv, _} = live(conn, "/n/n1")

    Phoenix.PubSub.broadcast(
      Polianka.PubSub,
      "node:n1",
      {:stream, "n1", %{"ev" => "text_delta", "text" => "half a thought"}}
    )

    Polianka.TestWait.until(fn -> LiveText.get("n1") != nil end)

    # lv shows the draft after LiveText's next flush: wait for it so the draft starts at the pinned clock
    Polianka.TestWait.until(fn -> render(lv) =~ "half a thought" end)
    {:ok, lv2, _} = live(conn, "/n/n1")
    assert render(lv2) =~ "half a thought"
    refute render(lv) =~ "may have stalled"

    # 1001 ms after the draft started, past the 1000 ms threshold: the tick flags the quiet stream
    Application.put_env(:polianka, :live_clock_ms, 1_001_001)

    Polianka.TestWait.until(fn ->
      send(lv.pid, {:live_tick, "n1"})
      render(lv) =~ "may have stalled"
    end)

    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:n1", {:stream, "n1", %{"ev" => "turn_done"}})
  end

  test "a replayed live draft whose text the window already shows committed is not shown twice", %{conn: conn} do
    :persistent_term.put({StubRead, :extra}, [
      %{entry_id: "4b", ord: 4, kind: "user", text: "q"},
      %{entry_id: "6", ord: 6, kind: "assistant_text", text: "committed reply"},
      %{entry_id: "7", ord: 7, kind: "user", text: "later"}
    ])

    {:ok, _lv, _} = live(conn, "/n/n1")

    Phoenix.PubSub.broadcast(
      Polianka.PubSub,
      "node:n1",
      {:stream, "n1", %{"ev" => "text_delta", "text" => "committed reply"}}
    )

    Process.sleep(200)
    {:ok, lv2, _} = live(conn, "/n/n1")
    assert length(Regex.scan(~r/committed reply/, render(lv2))) == 1
    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:n1", {:stream, "n1", %{"ev" => "turn_done"}})
  end

  test "a rejected answer raises a toast that stays until dismissed, and a question-set form sends answers", %{
    conn: conn
  } do
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> render_hook("answer", %{"ask" => "a1", "answer" => "boom"})
    assert_push_event(lv, "toast", %{kind: "err", text: "Answer not sent (answers: required)."})
    assert render(lv) =~ "Answer not sent"
    assert PoliankaWeb.Layouts.shell_js() =~ "phx:toast"
    refute PoliankaWeb.Layouts.shell_js() =~ ~r/kind===.err.[^;]*setTimeout/

    lv
    |> render_hook("answer", %{
      "ask" => "a1",
      "answers" => %{"q1" => %{"text" => "idea 3"}, "q2" => %{"text" => ""}, "q3" => %{"options" => ["", "m"]}}
    })

    assert_receive {:act, :answer, "a1",
                    %{"answers" => %{"q1" => %{"text" => "idea 3"}, "q3" => %{"options" => ["m"]}} = m},
                    [{:idem_key, "ask:a1:" <> _}, {:node, "n1"} | _]}

    refute Map.has_key?(m, "q2")
  end

  test "an answer still running past the page's cap is on its way, not refused", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> render_hook("answer", %{"ask" => "a1", "answer" => "slow"})
    assert_receive {:act, :answer, "a1", "slow", _}
    refute_push_event(lv, "toast", %{kind: "err"})
    refute render(lv) =~ "Answer not sent"
  end

  test "an empty single answer raises the same error toast instead of doing nothing", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/n/n1")
    lv |> render_hook("answer", %{"ask" => "a1", "answer" => "   "})
    assert_push_event(lv, "toast", %{kind: "err", text: "Answer not sent (type an answer first)."})
  end

  test "several-question cards render one form with a field per question" do
    a = %{
      "id" => "qs1",
      "takeaway" => "Two things",
      "status" => "open",
      "allow_partial" => true,
      "questions" => [
        %{"id" => "a", "question" => "Which?", "options" => [%{"id" => "x", "label" => "Ex"}], "recommended" => "x"},
        %{"id" => "b", "question" => "Which many?", "multi" => true, "options" => ["m", "n"]},
        %{"id" => "c", "question" => "Free?"}
      ]
    }

    html = Phoenix.LiveViewTest.render_component(&Components.ask_card/1, a: a)

    assert html =~ ~s(name="answers[a][option]") and html =~ ~s(name="answers[b][options][]") and
             html =~ ~s(name="answers[c][text]")

    refute html =~ ~s(name="answer")
  end

  test "access cards send option ids and hide edit" do
    a = %{
      "id" => "a1",
      "takeaway" => "More access",
      "irreversible_class" => "access",
      "status" => "open",
      "options" => [
        %{"id" => "allow", "label" => "Allow"},
        %{"id" => "edit", "label" => "Edit"},
        %{"id" => "deny", "label" => "Deny"}
      ]
    }

    html = Phoenix.LiveViewTest.render_component(&Components.ask_card/1, a: a)
    assert html =~ ~s(phx-value-answer="allow")
    assert html =~ ~s(phx-value-answer="deny")
    assert html =~ ">Allow<"
    refute html =~ ~s(phx-value-answer="edit")
  end

  test "action cards render a button for every option (approve, always-allow, reject)" do
    ids = ~w(approve grant_session grant_24h grant_topic grant_all_24h grant_all_7d grant_all_topic reject)

    a = %{
      "id" => "a2",
      "takeaway" => "Run deploy?",
      "irreversible_class" => "action",
      "status" => "open",
      "options" => Enum.map(ids, &%{"id" => &1, "label" => &1, "consequence" => "c"})
    }

    html = Phoenix.LiveViewTest.render_component(&Components.ask_card/1, a: a)
    for id <- ids, do: assert(html =~ ~s(phx-value-answer="#{id}"), id)
  end

  test "row 98: grant_* options go on the Always allow row, allow-once stays in the main buttons" do
    a = %{
      "id" => "a3",
      "takeaway" => "Upload?",
      "irreversible_class" => "action",
      "status" => "open",
      "gate" => %{"allows" => "upload to a.example"},
      "grant_ref" => "g7",
      "options" => Enum.map(~w(approve grant_session grant_24h reject), &%{"id" => &1, "label" => &1})
    }

    html = Phoenix.LiveViewTest.render_component(&Components.ask_card/1, a: a)
    [main, always] = String.split(html, "data-ask-always", parts: 2)
    assert main =~ ~s(phx-value-answer="approve") and main =~ ~s(phx-value-answer="reject")
    refute main =~ "grant_session"
    assert always =~ "Always allow" and always =~ ~s(phx-value-answer="grant_24h") and always =~ "upload to a.example"
    assert html =~ "grant g7 did not cover this."

    closed =
      Phoenix.LiveViewTest.render_component(&Components.ask_card/1,
        a: Map.put(a, "status", "answered")
      )

    refute closed =~ "data-ask-always"
  end

  test "static assets are served", %{conn: conn} do
    for path <- ~w(/static/core.css /static/app.js /assets/phoenix/phoenix.min.js /assets/lv/phoenix_live_view.min.js) do
      assert get(conn, path).status == 200, path
    end
  end

  defp bubbles(lv, s), do: render(lv) |> String.split(s) |> length() |> Kernel.-(1)

  test "dblstream: one assistant copy at every step of a streamed reply, and after a reconnect", %{conn: conn} do
    :persistent_term.put({StubRead, :extra}, [%{entry_id: "4b", ord: 4, kind: "user", text: "q"}])
    {:ok, lv, _} = live(conn, "/n/n1")

    d = fn t ->
      Phoenix.PubSub.broadcast(Polianka.PubSub, "node:n1", {:stream, "n1", %{"ev" => "text_delta", "text" => t}})
    end

    d.("Zeta ")
    Polianka.TestWait.until(fn -> live_text_has?("n1", "Zeta") end)
    Polianka.TestWait.until(fn -> bubbles(lv, "Zeta") == 1 end)
    assert bubbles(lv, "Zeta") == 1
    # deltas still buffered in LiveText when a page (re)connects must not show twice
    d.("Omega ")
    {:ok, lv2, _} = live(conn, "/n/n1")
    Polianka.TestWait.until(fn -> live_text_has?("n1", "Omega") end)

    Polianka.TestWait.until(fn ->
      Enum.all?([lv, lv2], &(bubbles(&1, "Zeta") == 1 and bubbles(&1, "Omega") == 1))
    end)

    for v <- [lv, lv2] do
      assert bubbles(v, "Zeta") == 1
      assert bubbles(v, "Omega") == 1
    end

    d.("Kapp4")
    Polianka.TestWait.until(fn -> Enum.all?([lv, lv2], &(bubbles(&1, "Kapp4") == 1)) end)
    for v <- [lv, lv2], do: assert(bubbles(v, "Kapp4") == 1)
    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:n1", {:stream, "n1", %{"ev" => "text_done"}})
    Polianka.TestWait.until(fn -> LiveText.get("n1") == nil end)
    Polianka.TestWait.until(fn -> Enum.all?([lv, lv2], &(bubbles(&1, "Zeta") == 1)) end)
    for v <- [lv, lv2], do: assert(bubbles(v, "Zeta") == 1)

    :persistent_term.put({StubRead, :extra}, [
      %{entry_id: "4b", ord: 4, kind: "user", text: "q"},
      %{entry_id: "6", ord: 6, kind: "assistant_text", text: "Zeta Omega Kapp4"}
    ])

    for v <- [lv, lv2], do: send(v.pid, {:events, [%{node: "n1"}]})
    Process.sleep(100)
    for v <- [lv, lv2], do: assert(bubbles(v, "Zeta") == 1)
    Phoenix.PubSub.broadcast(Polianka.PubSub, "node:n1", {:stream, "n1", %{"ev" => "turn_done"}})
    Process.sleep(150)
    {:ok, lv3, _} = live(conn, "/n/n1")
    for v <- [lv, lv2, lv3], do: assert(bubbles(v, "Zeta") == 1)
  end

  describe "refresh_flags/1" do
    test "meta events touch nothing, deltas only the transcript, cards reload asks" do
      f = &PoliankaWeb.SessionLive.refresh_flags/1
      assert f.([%{"type" => "presence.changed"}]) == %{asks: false, tx: false, node: false}
      assert f.([%{"type" => "tool.done"}]) == %{asks: false, tx: true, node: false}
      assert f.([%{"type" => "session.status"}]) == %{asks: false, tx: true, node: true}
      assert %{asks: true} = f.([%{"type" => "ask.created"}])
      assert %{asks: true, node: true, tx: true} = f.([%{}])
    end
  end

  test "report_event?/1 skips meta events" do
    refute PoliankaWeb.ReportLive.report_event?(%{"type" => "presence.changed"})
    assert PoliankaWeb.ReportLive.report_event?(%{"type" => "result.created"})
  end

  # the projected rows come from the real reducer
  defp ms_ev(type, p, sec),
    do: %{
      "id" => "e#{sec}#{type}",
      "topic" => "t1",
      "seq" => sec,
      "type" => type,
      "class" => "control",
      "origin" => "core",
      "ts" => "2026-11-25T00:00:0#{sec}Z",
      "payload" => p
    }

  defp put_ms(evs) do
    st = Enum.reduce(evs, Polianka.Projection.new(), &Polianka.Projection.apply(&2, &1))
    :persistent_term.put({StubRead, :ms}, Polianka.Projection.rows(st, "message_status"))
  end

  # message `cid` reaches `kind` (the events the edge and the topic log write for it)
  defp ms_at(cid, kind) do
    evs = :persistent_term.get({StubRead, :ms_evs}, [])
    n = length(evs) + 1

    new =
      case kind do
        :sending -> [ms_ev("command.created", %{"cmd_id" => cid, "target" => "n1"}, n)]
        :failed -> [ms_ev("command.result", %{"cmd_id" => cid, "state" => "failed", "reason" => "x"}, n)]
        {:accepted, st} -> [ms_ev("command.result", %{"cmd_id" => cid, "state" => st, "node" => "n1"}, n)]
        how when is_binary(how) -> [ms_ev("input.delivered", %{"node" => "n1", "cmd_id" => cid, "how" => how}, n)]
      end

    evs = evs ++ new
    :persistent_term.put({StubRead, :ms_evs}, evs)
    put_ms(evs)
  end

  describe "bubble states from the projection" do
    setup do
      on_exit(fn -> for k <- [:ms, :ms_evs, :cmds, :extra], do: :persistent_term.erase({StubRead, k}) end)
    end

    test "steer during a long tool call is queued, never 'not confirmed', then delivered and read", %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/n1")
      lv |> form("#composer-n1", %{"text" => "steer me"}) |> render_submit(%{"as" => "send", "idem" => "k-long"})
      assert_receive {:act, :send, "n1", "steer me", _}
      created = ms_ev("command.created", %{"cmd_id" => "c1", "target" => "n1"}, 1)
      :persistent_term.put({StubRead, :cmds}, [%{"id" => "c1", "idem_key" => "k-long", "status" => "ok"}])
      put_ms([created, ms_ev("command.result", %{"cmd_id" => "c1", "state" => "queued", "node" => "n1"}, 2)])
      send(lv.pid, {:pend_check, "n1", "k-long"})
      assert has_element?(lv, "#e-pend-k-long.pend-queued", "waiting for the agent's tool call to finish")
      refute render(lv) =~ "not confirmed"
      refute has_element?(lv, "#e-pend-k-long .pend-acts")

      put_ms([created, ms_ev("input.delivered", %{"node" => "n1", "cmd_id" => "c1", "how" => "steer"}, 3)])
      push_events(lv, [%{"type" => "input.delivered", "node" => "n1", "payload" => %{"cmd" => "c1", "how" => "steer"}}])
      assert has_element?(lv, "#e-pend-k-long.pend-delivered", "delivered")
      :persistent_term.put({StubRead, :extra}, [%{entry_id: "11", kind: "user", text: "steer me"}])
      push_events(lv, [%{node: "n1", kind: "entry"}])
      assert has_element?(lv, "#e-11.entry.user", "read")
      refute has_element?(lv, "#e-pend-k-long")
      refute render(lv) =~ "not confirmed"
    end

    test "failed and restarting bubbles", %{conn: conn} do
      :persistent_term.put({StubRead, :cmds}, [
        %{"id" => "c8", "idem_key" => "r-h", "delivered" => %{"how" => "restarting"}},
        %{"id" => "c9", "idem_key" => "r-f", "status" => "failed"}
      ])

      put_ms([
        ms_ev("command.created", %{"cmd_id" => "c8", "target" => "n1"}, 1),
        ms_ev("command.result", %{"cmd_id" => "c8", "state" => "restarting", "node" => "n1"}, 2),
        ms_ev("command.created", %{"cmd_id" => "c9", "target" => "n1"}, 1),
        ms_ev("command.result", %{"cmd_id" => "c9", "state" => "failed", "reason" => "x"}, 2)
      ])

      {:ok, lv, _} = live(conn, "/n/n1")
      render_hook(lv, "restore_pending", %{"items" => for(i <- ~w(r-h r-f), do: %{"idem" => i, "text" => "m " <> i})})
      assert has_element?(lv, "#e-pend-r-h.pend-restarting", "session restarting")
      assert has_element?(lv, "#e-pend-r-f.pend-failed", "Resend")
    end

    test "a restored bubble whose row joined other messages clears by its command id, not its text", %{conn: conn} do
      # jcode joins messages queued while busy into one row, so the row's text is longer than the restored bubble's
      :persistent_term.put({StubRead, :cmds}, [%{"id" => "c1", "idem_key" => "k-j", "status" => "ok"}])

      put_ms([
        ms_ev("command.created", %{"cmd_id" => "c1", "target" => "n1"}, 1),
        ms_ev("command.result", %{"cmd_id" => "c1", "state" => "queued", "node" => "n1"}, 2)
      ])

      joined = %{
        entry_id: "j1",
        kind: "user",
        role: "user",
        body: %{"text" => "fix the render and then the tests", "src" => "native", "actor" => "lili", "cmd_id" => "c1"}
      }

      :persistent_term.put({StubRead, :extra}, [joined])
      {:ok, lv, _} = live(conn, "/n/n1")
      render_hook(lv, "restore_pending", %{"items" => [%{"idem" => "k-j", "text" => "fix the render"}]})

      refute has_element?(lv, "#e-pend-k-j"), "the restored bubble stayed beside the row that carries its command id"
      assert has_element?(lv, ".entry.user", "fix the render and then the tests")
    end

    test "a status event and the row it belongs to arriving together leave no bubble beside the row", %{conn: conn} do
      on_exit(fn -> :persistent_term.erase({StubRead, :extra}) end)
      {:ok, lv, _} = live(conn, "/n/n1")
      lv |> form("#composer-n1", %{"text" => "same batch"}) |> render_submit(%{"as" => "send", "idem" => "k-batch"})
      assert has_element?(lv, "#e-pend-k-batch.pend")

      row = %{
        entry_id: "u:batch-1",
        kind: "user",
        role: "user",
        ts: DateTime.utc_now() |> DateTime.to_iso8601(),
        body: %{"text" => "same batch", "src" => "native", "actor" => "lili", "cmd_id" => "c1"}
      }

      put_ms([
        ms_ev("command.created", %{"cmd_id" => "c1", "target" => "n1"}, 1),
        ms_ev("command.result", %{"cmd_id" => "c1", "state" => "queued", "node" => "n1"}, 2),
        ms_ev("turn.started", %{"cmd_id" => "c1", "node" => "n1"}, 3)
      ])

      # the agent has already answered something and its row is shown below the bubble, so a stored row for
      # the message is no longer adopted into the bubble's place: it must be cleared instead
      earlier = %{
        entry_id: "a:batch-0",
        kind: "assistant_text",
        role: "assistant",
        ts: DateTime.utc_now() |> DateTime.to_iso8601(),
        body: %{"text" => "working on it"}
      }

      :persistent_term.put({StubRead, :extra}, [earlier])
      push_events(lv, [%{node: "n1", kind: "entry"}])
      assert has_element?(lv, "#e-pend-k-batch.pend")
      :persistent_term.put({StubRead, :extra}, [earlier, row])

      # one batch of events: the status change that re-inserts the bubble and the stored row that removes it
      push_events(lv, [
        %{"type" => "turn.started", "node" => "n1", "payload" => %{"cmd" => "c1"}},
        %{node: "n1", kind: "entry"}
      ])

      assert lv |> element(".entry.user", "same batch") |> render() =~ "same batch"
      refute has_element?(lv, ".entry.user.pend", "same batch"), "the read bubble stayed beside its stored row"
    end

    test "a bubble the hub then reports read drops beside its row the page already shows", %{conn: conn} do
      on_exit(fn -> :persistent_term.erase({StubRead, :extra}) end)
      {:ok, lv, _} = live(conn, "/n/n1")
      lv |> form("#composer-n1", %{"text" => "late read"}) |> render_submit(%{"as" => "send", "idem" => "k-late"})
      assert has_element?(lv, "#e-pend-k-late.pend")

      # the stored row has a clock a minute behind and no command id, so it does not take the bubble on its own
      ts = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()

      row = %{
        entry_id: "u:late-1",
        kind: "user",
        role: "user",
        ts: ts,
        body: %{"text" => "late read", "src" => "native", "actor" => "lili"}
      }

      :persistent_term.put({StubRead, :extra}, [row])
      push_events(lv, [%{node: "n1", kind: "entry"}])
      assert has_element?(lv, "#e-pend-k-late.pend"), "precondition: the row alone should not take the bubble"
      assert has_element?(lv, ".entry.user", "late read")

      # the hub then reports the message read: the bubble must not stay beside the row it has already shown
      put_ms([
        ms_ev("command.created", %{"cmd_id" => "c1", "target" => "n1"}, 1),
        ms_ev("command.result", %{"cmd_id" => "c1", "state" => "queued", "node" => "n1"}, 2),
        ms_ev("turn.started", %{"cmd_id" => "c1", "node" => "n1"}, 3)
      ])

      push_events(lv, [%{"type" => "turn.started", "node" => "n1", "payload" => %{"cmd" => "c1"}}])
      refute has_element?(lv, "#e-pend-k-late"), "the read bubble stayed beside its stored row"
      assert has_element?(lv, ".entry.user", "late read")
    end
  end

  # out-of-order-live: a windowed transcript with ords, as Read.Nodes.transcript/2 returns it (the newest rows before
  # a cursor), so the page's order can be checked against the stored order
  defmodule WindowRead do
    @moduledoc false
    alias PoliankaWeb.SessionLiveTest.StubRead

    def rows, do: :persistent_term.get({__MODULE__, :rows}, [])

    def transcript("n1", opts) do
      before = opts[:before]
      limit = min(opts[:limit] || 100, 500)
      eligible = rows() |> Enum.sort_by(& &1.ord) |> Enum.filter(fn r -> before == nil or r.ord < before end)
      page = Enum.take(eligible, -limit)
      cursor = if length(eligible) > length(page), do: hd(page).ord, else: nil
      {:ok, %{entries: page, cursor: cursor}}
    end

    def transcript(nid, opts), do: StubRead.transcript(nid, opts)
    def node(nid), do: StubRead.node(nid)
    def open_asks(nid), do: StubRead.open_asks(nid)
    def models(nid), do: StubRead.models(nid)
    def spawn_task(nid), do: StubRead.spawn_task(nid)
    def commands(nid), do: StubRead.commands(nid)
    def message_status(nid, opts), do: StubRead.message_status(nid, opts)
  end

  @ooo_msg "i uploaded them! can you find their data asset ids and then create a script"

  defp ooo_kind(ord), do: if(rem(ord, 20) == 0, do: "user", else: "assistant_text")

  defp ooo_row(ord, kind, text, extra \\ %{}) do
    ts = DateTime.add(~U[2026-12-02 16:00:00Z], ord, :second) |> DateTime.to_iso8601()
    id = if kind == "user", do: "u#{ord}", else: "a#{ord}"
    Map.merge(%{entry_id: id, ord: ord, ts: ts, kind: kind, text: text}, extra)
  end

  defp ooo_store(rows), do: :persistent_term.put({WindowRead, :rows}, WindowRead.rows() ++ rows)

  defp ooo_agent(from, to), do: for(ord <- from..to, do: ooo_row(ord, "assistant_text", "reply #{ord}"))

  # the entry rows of the page in DOM order (pending bubbles included)
  defp ooo_order(lv) do
    ~r/id="(e-[^"]+)"/
    |> Regex.scan(render(lv), capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.filter(&String.match?(&1, ~r/^e-(a|u|pend)/))
  end

  describe "rows stored with ords keep their stored order (out-of-order-live)" do
    setup do
      :persistent_term.put({WindowRead, :rows}, for(ord <- 0..413, do: ooo_row(ord, ooo_kind(ord), "row #{ord}")))
      Application.put_env(:polianka, :test_web_read, WindowRead)

      on_exit(fn ->
        Application.put_env(:polianka, :test_web_read, StubRead)
        :persistent_term.erase({WindowRead, :rows})
        for k <- [:cmds, :ms, :ms_evs], do: :persistent_term.erase({StubRead, k})
      end)

      :ok
    end

    test "a sent message takes its stored row's place, before the agent rows stored behind it", %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/n1")
      assert List.last(ooo_order(lv)) == "e-a413"

      lv |> form("#composer-n1", %{"text" => @ooo_msg}) |> render_submit(%{"as" => "send", "idem" => "k-1"})
      assert_receive {:act, :send, "n1", @ooo_msg, _}
      assert has_element?(lv, "#e-pend-k-1")

      ooo_store([ooo_row(414, "user", @ooo_msg, %{body: %{cmd_id: "c1"}})] ++ ooo_agent(415, 420))
      push_events(lv, [%{node: "n1", kind: "entry"}])

      assert Enum.take(ooo_order(lv), -8) == ["e-a413", "e-u414"] ++ for(ord <- 415..420, do: "e-a#{ord}")
      refute has_element?(lv, "#e-pend-k-1")
    end

    test "a fresh mount shows the stored message once, in stored order", %{conn: conn} do
      ooo_store([ooo_row(414, "user", @ooo_msg, %{body: %{cmd_id: "c1"}})] ++ ooo_agent(415, 420))
      {:ok, lv, _} = live(conn, "/n/n1")
      assert Enum.take(ooo_order(lv), -8) == ["e-a413", "e-u414"] ++ for(ord <- 415..420, do: "e-a#{ord}")
    end

    test "a restored bubble whose row is already shown goes away, the row stays in stored order", %{conn: conn} do
      ooo_store([ooo_row(414, "user", @ooo_msg, %{body: %{cmd_id: "c1"}})] ++ ooo_agent(415, 420))
      :persistent_term.put({StubRead, :cmds}, [%{"id" => "c1", "idem_key" => "k-1", "status" => "ok"}])

      put_ms([
        ms_ev("command.created", %{"cmd_id" => "c1", "target" => "n1"}, 1),
        ms_ev("input.delivered", %{"node" => "n1", "cmd_id" => "c1", "how" => "prompt"}, 2)
      ])

      {:ok, lv, _} = live(conn, "/n/n1")
      render_hook(lv, "restore_pending", %{"items" => [%{"idem" => "k-1", "text" => @ooo_msg}]})

      refute has_element?(lv, "#e-pend-k-1")
      assert Enum.take(ooo_order(lv), -8) == ["e-a413", "e-u414"] ++ for(ord <- 415..420, do: "e-a#{ord}")
    end

    test "a stored message that arrives after the agent rows is rebuilt in stored order", %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/n1")
      lv |> form("#composer-n1", %{"text" => @ooo_msg}) |> render_submit(%{"as" => "send", "idem" => "k-1"})
      assert_receive {:act, :send, "n1", @ooo_msg, _}
      ooo_store(ooo_agent(415, 420))
      push_events(lv, [%{node: "n1", kind: "entry"}])
      ooo_store([ooo_row(414, "user", @ooo_msg, %{body: %{cmd_id: "c1"}})])
      push_events(lv, [%{node: "n1", kind: "entry"}])

      assert Enum.take(ooo_order(lv), -8) == ["e-a413", "e-u414"] ++ for(ord <- 415..420, do: "e-a#{ord}")
      refute has_element?(lv, "#e-pend-k-1")
    end

    test "a delivered message whose row fell out of the newest window does not reappear below the rows after a reorder",
         %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/n1")
      lv |> form("#composer-n1", %{"text" => @ooo_msg}) |> render_submit(%{"as" => "send", "idem" => "k-1"})
      assert_receive {:act, :send, "n1", @ooo_msg, _}
      :persistent_term.put({StubRead, :cmds}, [%{"id" => "c1", "idem_key" => "k-1", "status" => "ok"}])
      ms_at("c1", "steer")
      send(lv.pid, {:pend_check, "n1", "k-1"})
      assert has_element?(lv, "#e-pend-k-1.pend-delivered")

      # the row is stored at 414; agent rows 415..514 land, so the newest window no longer holds 414
      ooo_store([ooo_row(414, "user", @ooo_msg, %{body: %{cmd_id: "c1"}})] ++ ooo_agent(415, 514))
      push_events(lv, [%{node: "n1", kind: "entry"}])
      assert List.last(ooo_order(lv)) == "e-a514"

      # a late row lands inside the window (ords 450 and up shift by one): the page rebuilds in stored order
      shifted = for r <- WindowRead.rows(), do: if(r.ord >= 450, do: %{r | ord: r.ord + 1}, else: r)

      :persistent_term.put(
        {WindowRead, :rows},
        shifted ++ [ooo_row(450, "assistant_text", "late reply", %{entry_id: "a450b"})]
      )

      push_events(lv, [%{node: "n1", kind: "entry"}])

      refute has_element?(lv, "#e-pend-k-1")
      assert List.last(ooo_order(lv)) == "e-a514"
    end

    test "a restored bubble with no command match, row already shown: one copy, in stored order", %{conn: conn} do
      ooo_store([ooo_row(414, "user", @ooo_msg, %{body: %{cmd_id: "c1"}})] ++ ooo_agent(415, 420))
      {:ok, lv, _} = live(conn, "/n/n1")
      render_hook(lv, "restore_pending", %{"items" => [%{"idem" => "k-1", "text" => @ooo_msg}]})

      assert Enum.take(ooo_order(lv), -8) == ["e-a413", "e-u414"] ++ for(ord <- 415..420, do: "e-a#{ord}")
      refute has_element?(lv, "#e-pend-k-1")
    end

    test "a sent message stays once and in place after switching away and back, loading older rows and a refresh",
         %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/n1")
      lv |> form("#composer-n1", %{"text" => @ooo_msg}) |> render_submit(%{"as" => "send", "idem" => "k-1"})
      assert_receive {:act, :send, "n1", @ooo_msg, _}
      ooo_store([ooo_row(414, "user", @ooo_msg, %{body: %{cmd_id: "c1"}})] ++ ooo_agent(415, 420))
      push_events(lv, [%{node: "n1", kind: "entry"}])
      assert has_element?(lv, "#e-u414")

      # 110 more agent rows push 414 out of the newest @first (100) window; switch away and back in the same LiveView
      ooo_store(ooo_agent(421, 530))
      push_events(lv, [%{node: "n1", kind: "entry"}])
      render_patch(lv, "/n/n2")
      render_patch(lv, "/n/n1")
      refute has_element?(lv, "#e-u414")

      render_hook(lv, "load_older", %{})
      ooo_store(ooo_agent(531, 535))
      push_events(lv, [%{node: "n1", kind: "entry"}])

      order = ooo_order(lv)
      assert Enum.count(order, &(&1 == "e-u414")) == 1
      refute Enum.any?(order, &String.starts_with?(&1, "e-pend"))
      assert length(Regex.scan(~r/#{@ooo_msg}/, render(lv))) == 1
      i = Enum.find_index(order, &(&1 == "e-u414"))
      assert Enum.at(order, i - 1) == "e-a413" and Enum.at(order, i + 1) == "e-a415"
      assert List.last(order) == "e-a535"
    end

    test "a stored replay of the same command is shown once", %{conn: conn} do
      ooo_store(
        [ooo_row(414, "user", @ooo_msg, %{body: %{cmd_id: "c1"}})] ++
          ooo_agent(415, 417) ++
          [ooo_row(418, "user", @ooo_msg, %{entry_id: "u418", body: %{cmd_id: "c1"}})] ++ ooo_agent(419, 420)
      )

      {:ok, lv, _} = live(conn, "/n/n1")
      order = ooo_order(lv)
      assert "e-u414" in order
      refute "e-u418" in order
      assert length(Regex.scan(~r/#{@ooo_msg}/, render(lv))) == 1
    end

    test "the first paint is the whole window and the connected page adds no rows above it", %{conn: conn} do
      dead = conn |> get("/n/n1") |> html_response(200)
      assert length(Enum.uniq(Regex.scan(~r/id="e-a\d+"|id="e-u\d+"/, dead))) == 100

      {:ok, lv, _} = live(conn, "/n/n1")
      order = ooo_order(lv)
      assert length(order) == 100
      assert List.first(order) == "e-a314"
      assert List.last(order) == "e-a413"
    end
  end

  test "the dead render hides the transcript until the pin script has pinned and revealed it", %{conn: conn} do
    html = conn |> get("/n/n1") |> html_response(200)
    assert html =~ ~r/id="transcript-n1"[^>]*style="visibility:hidden"/
    assert html =~ ~s|finally{if(e)e.style.visibility=""}|
    {:ok, _lv, live_html} = live(conn, "/n/n1")
    refute live_html =~ "visibility:hidden"
  end

  test "the page's topic is a socket assign set on load and on a switch, not derived per render", %{conn: conn} do
    {:ok, lv, html} = live(conn, "/n/n1")
    assert html =~ ~s(id="menu-topic-settings")
    assert :sys.get_state(lv.pid).socket.assigns.cur_topic == "t1"
    render_patch(lv, "/n/n2")
    assert :sys.get_state(lv.pid).socket.assigns.cur_topic == "t1"
  end
end
