defmodule PoliankaWeb.MessageStatusGoldenTest do
  @moduledoc """
  Golden for the bubble of a message Lili sends, one scenario at a time, on the session page of a worker
  (n1) and on the manager chat (nr, the same LiveView on the topic's root session). The bubble reads
  the projected `message_status` rows (folded here by the real reducer): one state per message, one label table.
  The topic overview renders no per-message state at all (see the last test). The inbox shows the real state of the
  follow-up it sent (test/web/auditui_test.exs, "a sent resume shows its real message state").
  """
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
    def transcript(_nid, _opts), do: {:ok, %{entries: [], cursor: nil}}
    def open_asks(_), do: {:ok, []}
    def models(_), do: {:ok, %{models: [], current: "claude-opus", effort: "high"}}
    def spawn_task(_), do: nil
    def commands(_), do: {:ok, :persistent_term.get({__MODULE__, :cmds}, [])}

    def message_status(_nid, opts) do
      rows = :persistent_term.get({__MODULE__, :ms}, [])
      {:ok, if(ids = opts[:ids], do: Enum.filter(rows, &(&1["cmd_id"] in ids)), else: rows)}
    end
  end

  defmodule StubActions do
    def send(nid, text, opts),
      do:
        (
          send(:persistent_term.get(:msg_golden_pid), {:act, :send, nid, text, opts})
          {:ok, "c1"}
        )

    def retry_command(cid, opts),
      do:
        (
          send(:persistent_term.get(:msg_golden_pid), {:act, :retry_command, cid, opts})
          {:ok, cid}
        )

    def abort(_), do: {:ok, "c2"}
    def clear_queue(_), do: {:ok, "c5"}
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
    :persistent_term.put(:msg_golden_pid, self())
    on_exit(fn -> for k <- [:cmds, :ms], do: :persistent_term.erase({StubRead, k}) end)
    {:ok, conn: build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})}
  end

  defp ev(type, p, sec),
    do: %{
      "id" => "e#{sec}#{type}#{p["how"]}#{p["state"]}",
      "topic" => "t1",
      "seq" => sec,
      "type" => type,
      "class" => "control",
      "origin" => "core",
      "ts" => "2026-11-25T00:00:0#{sec}Z",
      "payload" => p
    }

  defp created(nid), do: ev("command.created", %{"cmd_id" => "c1", "op" => "rpc", "target" => nid}, 1)

  defp result(nid, state, extra \\ %{}),
    do: ev("command.result", Map.merge(%{"cmd_id" => "c1", "state" => state, "node" => nid}, extra), 2)

  defp deliv(nid, how), do: ev("input.delivered", %{"node" => nid, "cmd" => "c1", "how" => how}, 3)

  defp hub(extra), do: [Map.merge(%{"id" => "c1", "idem_key" => "k1", "status" => "ok"}, extra)]

  # {name, hub commands (idem_key to command), projection events from a node, css state, label text, Resend shown}
  defp scenarios do
    [
      {"normal send is delivered", hub(%{"delivered" => %{"how" => "prompt"}}), &[created(&1), deliv(&1, "prompt")],
       "delivered", "delivered", false},
      {"steer during a tool call waits", hub(%{}), &[created(&1), result(&1, "queued")], "queued",
       "waiting for the agent's tool call to finish", false},
      {"follow-up while busy waits", hub(%{"delivered" => %{"how" => "queued"}}), &[created(&1), deliv(&1, "queued")],
       "queued", "queued", false},
      {"host restart mid-delivery", hub(%{"delivered" => %{"how" => "restarting"}}),
       &[created(&1), result(&1, "restarting")], "restarting", "session restarting", false},
      {"session ended before delivery", hub(%{"status" => "failed"}),
       &[created(&1), result(&1, "failed", %{"reason" => "session ended"})], "failed", "not sent", true},
      {"injected user row beats a late queued mark", hub(%{"delivered" => %{"how" => "injected"}}),
       &[created(&1), deliv(&1, "injected"), result(&1, "queued")], "delivered", "delivered", false}
    ]
  end

  defp send_msg(lv, nid) do
    lv |> form("#composer-#{nid}", %{"text" => "hello"}) |> render_submit(%{"as" => "send", "idem" => "k1"})
    assert_receive {:act, :send, ^nid, "hello", _}
  end

  defp put_ms(evs) do
    st = Enum.reduce(evs, Polianka.Projection.new(), &Polianka.Projection.apply(&2, &1))
    :persistent_term.put({StubRead, :ms}, Polianka.Projection.rows(st, "message_status"))
  end

  @names [
    "normal send is delivered",
    "steer during a tool call waits",
    "follow-up while busy waits",
    "host restart mid-delivery",
    "session ended before delivery",
    "injected user row beats a late queued mark"
  ]

  for nid <- ["n1", "nr"], {name, idx} <- Enum.with_index(@names) do
    test "#{name}: #{nid} page", %{conn: conn} do
      {_, hub_cmds, evs, css, label, resend} = Enum.at(scenarios(), unquote(idx))
      {:ok, lv, _} = live(conn, "/n/#{unquote(nid)}")
      send_msg(lv, unquote(nid))
      :persistent_term.put({StubRead, :cmds}, hub_cmds)
      put_ms(evs.(unquote(nid)))
      send(lv.pid, {:pend_check, unquote(nid), "k1"})
      html = render(lv)
      assert has_element?(lv, "#e-pend-k1.pend-#{css}", label), html
      assert has_element?(lv, "#e-pend-k1 .pend-acts") == resend
      refute html =~ "not confirmed"
    end
  end

  for nid <- ["n1", "nr"] do
    test "expired after 24h: Resend shows (#{nid})", %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/#{unquote(nid)}")
      send_msg(lv, unquote(nid))
      :persistent_term.put({StubRead, :cmds}, hub(%{"status" => "expired"}))
      put_ms([created(unquote(nid)), ev("command.expired", %{"cmd_id" => "c1", "reason" => "not delivered in 24h"}, 4)])
      send(lv.pid, {:pend_check, unquote(nid), "k1"})
      render(lv)
      assert has_element?(lv, "#e-pend-k1.pend-expired", "expired")
      assert has_element?(lv, "#e-pend-k1 .pend-acts", "Resend")
    end

    test "resend after a failure re-runs the command and shows sending (#{nid})", %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/#{unquote(nid)}")
      send_msg(lv, unquote(nid))
      :persistent_term.put({StubRead, :cmds}, hub(%{"status" => "failed"}))
      put_ms([created(unquote(nid)), result(unquote(nid), "failed", %{"reason" => "x"})])
      send(lv.pid, {:pend_check, unquote(nid), "k1"})
      assert has_element?(lv, "#e-pend-k1.pend-failed .pend-acts", "Resend")
      lv |> element("#e-pend-k1 .pend-acts button", "Resend") |> render_click()
      assert_receive {:act, :retry_command, "c1", _}
      assert has_element?(lv, "#e-pend-k1.pend-sending")
      refute has_element?(lv, "#e-pend-k1.pend-failed")
    end

    test "duplicate send with one idem_key shows one bubble (#{nid})", %{conn: conn} do
      {:ok, lv, _} = live(conn, "/n/#{unquote(nid)}")
      send_msg(lv, unquote(nid))
      lv |> form("#composer-#{unquote(nid)}", %{"text" => "hello"}) |> render_submit(%{"as" => "send", "idem" => "k1"})
      assert render(lv) |> String.split(~s(id="e-pend-k1")) |> length() == 2
    end
  end

  test "topic overview renders no per-message bubble state" do
    for f <- [
          "lib/polianka_web/live/topic_live.ex",
          "lib/polianka_web/live/inbox_live/human.ex"
        ] do
      src = File.read!(f)

      for needle <- ["pend-", "Bubble.", "not sent", "cmd_state", "message_status"],
          do: refute(src =~ needle, "#{f} mentions #{needle}")
    end
  end
end
