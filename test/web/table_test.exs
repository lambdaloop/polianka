defmodule PoliankaWeb.TableTest do
  # the layout lives in the event store's meta table: serial
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias PoliankaWeb.{Fixtures, TableLayout}
  alias PoliankaWeb.TableLive.View

  @endpoint PoliankaWeb.Endpoint

  setup_all do
    PoliankaWeb.PagesTestEndpoint.ensure()
    Fixtures.start_core()
    {:ok, ids: %{topic: "t_tbl", child: "s_tbl_w"}}
  end

  # a sidebar model like Sidebar.Model builds it: one topic with a working session, one that needs Lili, one done
  defp node(id, over) do
    Map.merge(
      %{
        key: "s:" <> id,
        topic: "t_tbl",
        id: id,
        name: id,
        status: "running",
        live: true,
        done: false,
        unread: nil,
        kids: [],
        rep_new: 0,
        opened: 0,
        at: DateTime.to_iso8601(DateTime.utc_now()),
        jobs: 0,
        href: "/n/" <> id,
        cost: 0.42,
        now: "trying the wood grain",
        now_kind: :step
      },
      over
    )
  end

  defp side do
    kids = [
      node("s_tbl_w", %{}),
      node("s_tbl_ask", %{status: "needs_you", unread: :report}),
      node("s_tbl_done", %{done: true})
    ]

    [
      %{
        kind: "topic",
        key: "t:t_tbl",
        id: "t_tbl",
        name: "Table topic",
        kids: kids,
        need: 1,
        fail: 0,
        n: 3,
        n_done: 1,
        n_unseen: 0,
        href: "/t/t_tbl",
        alt: "/n/s_tbl_m",
        status: "working",
        manager: "s_tbl_m",
        unread: nil,
        done_open: false,
        prefs: PoliankaWeb.SidebarPrefs.empty()
      }
    ]
  end

  defp user, do: "table-test-#{System.unique_integer([:positive])}"

  # mounted alone (no live_session hooks), then given the sidebar model the Sidebar hook would assign
  defp open_table(u) do
    conn = build_conn() |> Plug.Test.init_test_session(%{"user" => u})
    {:ok, lv, _} = live_isolated(conn, PoliankaWeb.TableLive, session: %{"user" => u})
    :sys.replace_state(lv.pid, fn st -> %{st | socket: Phoenix.Component.assign(st.socket, :side, side())} end)
    send(lv.pid, :side_changed)
    lv
  end

  defp table_with(lv, key) do
    html = render(lv)
    assert html =~ ~s(id="#{key}")
    html
  end

  describe "layout store" do
    test "a saved position is read back and merged over earlier ones" do
      u = user()
      assert {:ok, %{"t:a" => {1.0, 2.0}}} = TableLayout.put(u, [%{"id" => "t:a", "x" => 1, "y" => 2}])
      assert {:ok, m} = TableLayout.put(u, [%{"id" => "s:b", "x" => -3.5, "y" => 4}])
      assert m == %{"t:a" => {1.0, 2.0}, "s:b" => {-3.5, 4.0}}
      assert TableLayout.get(u) == m
    end

    test "a malformed payload is refused as a whole and leaves the stored copy alone" do
      u = user()
      {:ok, _} = TableLayout.put(u, [%{"id" => "t:a", "x" => 1, "y" => 2}])

      for bad <- [
            [%{"id" => "t:a", "x" => "10", "y" => 2}],
            [%{"id" => "t:a", "x" => nil, "y" => 2}],
            [%{"id" => "t:a", "x" => 1.0e9, "y" => 2}],
            [%{"id" => "x:a", "x" => 1, "y" => 2}],
            [%{"id" => "t:a b", "x" => 1, "y" => 2}],
            [%{"id" => "t:a", "x" => 1}],
            [%{"id" => "t:ok", "x" => 5, "y" => 5}, "nope"],
            "nope"
          ] do
        assert {:error, :bad_item} = TableLayout.put(u, bad), inspect(bad)
      end

      assert TableLayout.get(u) == %{"t:a" => {1.0, 2.0}}
      assert {:error, :too_many} = TableLayout.put(u, for(i <- 1..2_001, do: %{"id" => "t:#{i}", "x" => 0, "y" => 0}))
    end

    test "a stored copy with junk entries keeps only the good ones" do
      assert {:ok, %{"t:a" => {1.0, 2.0}}} = TableLayout.decode(~s({"t:a":[1,2],"t:b":["x",2],"bad id":[1,1]}))
      assert :error = TableLayout.decode("[1,2]")
    end
  end

  describe "/table" do
    test "shows the topic note with its open session card, dot and string target", %{ids: ids} do
      html = table_with(open_table(user()), "t:#{ids.topic}")
      assert html =~ ~s(id="s:#{ids.child}")
      assert html =~ ~s(data-t="t:#{ids.topic}")
      assert html =~ ~s(class="ldot lk-working)
      assert html =~ ~s(class="ldot lk-ask)
      # the done session is not on the table, the one Lili has not seen has a gold edge
      refute html =~ ~s(id="s:s_tbl_done")
      assert html =~ ~r/id="s:s_tbl_ask"[^>]*data-new/
      assert html =~ "2 open"
      assert html =~ "Waiting on you"
      assert html =~ "Open manager"
      assert html =~ "Open session"
      assert html =~ ~s(phx-hook="TableCam")
      # the Table | Sessions switch goes back to the hub
      assert html =~ ~s(href="/")
    end

    test "a moved card stays where it was put after a remount, for that user only", %{ids: ids} do
      u = user()
      lv = open_table(u)
      table_with(lv, "s:#{ids.child}")
      ref = "s:#{ids.child}"

      render_hook(lv, "layout", %{"items" => [%{"id" => ref, "x" => 1234, "y" => -56}]})
      assert_reply(lv, %{ok: true})

      html = table_with(open_table(u), ref)
      assert html =~ ~r/id="#{ref}"[^>]*data-x="1234\.0"[^>]*data-y="-56\.0"/

      other = table_with(open_table(user()), ref)
      refute other =~ ~r/id="#{ref}"[^>]*data-x="1234\.0"/
    end

    test "a layout event with an unknown id or a bad value is refused", %{ids: ids} do
      u = user()
      lv = open_table(u)
      table_with(lv, "s:#{ids.child}")

      render_hook(lv, "layout", %{"items" => [%{"id" => "s:not-on-the-table", "x" => 1, "y" => 1}]})
      assert_reply(lv, %{ok: false, error: "unknown_item"})

      render_hook(lv, "layout", %{"items" => [%{"id" => "s:#{ids.child}", "x" => "1", "y" => 1}]})
      assert_reply(lv, %{ok: false, error: "bad_item"})

      render_hook(lv, "layout", %{"items" => "x"})
      assert_reply(lv, %{ok: false, error: "bad_item"})

      assert TableLayout.get(u) == %{}
    end

    test "cards of a moved note keep their place relative to it, a moved card stays put", %{ids: ids} do
      lv = open_table(user())
      table_with(lv, "s:#{ids.child}")
      side = side()
      prefs = PoliankaWeb.SidebarPrefs.empty()
      tk = "t:#{ids.topic}"
      sk = "s:#{ids.child}"

      base = View.build(side, prefs, %{})
      n0 = Enum.find(base.notes, &(&1.key == tk))
      c0 = Enum.find(base.cards, &(&1.key == sk))
      assert c0.color == n0.color

      moved = View.build(side, prefs, %{tk => {n0.x + 100, n0.y + 40}})
      c1 = Enum.find(moved.cards, &(&1.key == sk))
      assert {c1.x, c1.y} == {c0.x + 100, c0.y + 40}

      pinned = View.build(side, prefs, %{tk => {n0.x + 100, n0.y + 40}, sk => {7.0, 8.0}})
      assert %{x: 7.0, y: 8.0} = Enum.find(pinned.cards, &(&1.key == sk))
      assert MapSet.member?(base.keys, tk) and MapSet.member?(base.keys, sk)
    end
  end

  describe "pictures" do
    test "own_pics keeps rows whose picture is a sha256 blob and leaves the rest out" do
      rows = [
        %{"sid" => "s1", "picture" => %{"blob" => "sha256:#{String.duplicate("a", 64)}", "caption" => "x"}},
        %{"sid" => "s2", "picture" => nil},
        %{"sid" => "s3", "picture" => %{"blob" => "sha256:../../etc"}},
        %{"sid" => "s4", "picture" => %{"blob" => 42}},
        "junk"
      ]

      assert View.own_pics(rows) == %{"s1" => "/blob/#{String.duplicate("a", 64)}/d/thumb480"}
      assert View.own_pics(nil) == %{}
    end

    test "a card shows its session's picture when it has one and no picture otherwise", %{ids: ids} do
      prefs = PoliankaWeb.SidebarPrefs.empty()
      own = %{ids.child => "/blob/#{String.duplicate("b", 64)}/d/thumb480"}
      m = View.build(side(), prefs, %{}, own: own)
      by = Map.new(m.cards, &{&1.id, &1})

      assert %{pic: "/blob/" <> _, own: true} = by[ids.child]
      assert %{pic: nil, own: false} = by["s_tbl_ask"]
    end

    test "figure_pics takes the first image of each session's newest live claim" do
      a = String.duplicate("a", 64)
      b = String.duplicate("b", 64)
      p = String.duplicate("d", 64)

      results = [
        %{"node" => "s1", "post" => "p1", "created_at" => "2026-12-01T00:00:00Z"},
        %{"node" => "s1", "post" => "p2", "created_at" => "2026-12-02T00:00:00Z"},
        %{"node" => "s1", "post" => "p3", "created_at" => "2026-12-03T00:00:00Z", "superseded_by" => "r9"},
        %{"node" => "s1", "post" => "p4", "created_at" => "2026-12-04T00:00:00Z"},
        %{"node" => "s2", "post" => "p5", "created_at" => "2026-12-01T00:00:00Z", "status" => "retracted"},
        %{"node" => "s3", "post" => "p6", "created_at" => "2026-12-01T00:00:00Z"}
      ]

      attachments = [
        %{"post" => "p1", "idx" => 0, "kind" => "image", "blob" => "sha256:" <> a},
        %{"post" => "p2", "idx" => 1, "kind" => "image", "blob" => "sha256:" <> a},
        %{"post" => "p2", "idx" => 0, "kind" => "image", "blob" => "sha256:" <> b},
        %{"post" => "p3", "idx" => 0, "kind" => "image", "blob" => "sha256:" <> a},
        %{"post" => "p4", "idx" => 0, "kind" => "file", "blob" => "sha256:" <> a},
        %{"post" => "p5", "idx" => 0, "kind" => "image", "blob" => "sha256:" <> a},
        %{"post" => "p6", "idx" => 0, "kind" => "video", "blob" => "sha256:" <> a, "preview_blob" => "sha256:" <> p}
      ]

      assert View.figure_pics(results, attachments) == %{
               "s1" => "/blob/#{b}/d/thumb480",
               "s3" => "/blob/#{p}/d/thumb480"
             }

      assert View.figure_pics(nil, []) == %{}
    end

    test "the page reads session_cards and renders the own picture on that card", %{ids: ids} do
      h = String.duplicate("c", 64)
      prev = Application.get_env(:polianka, :test_web_read)
      Application.put_env(:polianka, :test_web_read, __MODULE__.CardsRead)

      :persistent_term.put({__MODULE__, :rows}, [
        %{"sid" => ids.child, "topic" => ids.topic, "picture" => %{"blob" => "sha256:" <> h}}
      ])

      f = String.duplicate("e", 64)

      :persistent_term.put({__MODULE__, :results}, [
        %{"node" => "s_tbl_ask", "post" => "pf", "created_at" => "2026-12-01"}
      ])

      :persistent_term.put({__MODULE__, :attachments}, [
        %{"post" => "pf", "idx" => 0, "kind" => "image", "blob" => "sha256:" <> f}
      ])

      on_exit(fn ->
        :persistent_term.erase({__MODULE__, :results})
        :persistent_term.erase({__MODULE__, :attachments})

        if prev,
          do: Application.put_env(:polianka, :test_web_read, prev),
          else: Application.delete_env(:polianka, :test_web_read)
      end)

      lv = open_table(user())
      send(lv.pid, :tbl_pics)
      html = render_async(lv)
      [card] = Regex.run(~r/<div[^>]*id="s:#{ids.child}"[^>]*>.*?<\/div>/s, html)
      assert card =~ ~s(data-own="1")
      assert html =~ "/blob/#{h}/d/thumb480"
      assert Regex.run(~r/<div[^>]*id="s:s_tbl_ask"[^>]*>/s, html) |> hd() =~ "data-own"
      assert html =~ "/blob/#{f}/d/thumb480"
      refute html =~ ~r/class="tpic" style="[^"]*\/pics\//
    end
  end

  describe "start cards" do
    test "starts keeps open start cards and leaves failed, closed and other asks out" do
      acc = fn extra -> JSON.encode!(Map.merge(%{"op" => "start", "session_name" => "rename-sessions"}, extra)) end

      rows = [
        %{
          "id" => "a_2",
          "status" => "open",
          "takeaway" => "start b?",
          "created_at" => 2,
          "access" => %{"op" => "start", "session_name" => "b"}
        },
        %{"id" => "a_1", "status" => "open", "takeaway" => "start?", "created_at" => 1, "access" => acc.(%{})},
        %{"id" => "a_3", "status" => "open", "access" => acc.(%{"failed" => "boom"})},
        %{"id" => "a_4", "status" => "answered", "access" => acc.(%{})},
        %{"id" => "a_5", "status" => "open", "access" => %{"op" => "grant"}},
        %{"id" => "a 6", "status" => "open", "access" => acc.(%{})},
        "junk"
      ]

      assert [%{aid: "a_1", name: "rename-sessions"}, %{aid: "a_2", name: "b"}] = View.starts(rows)
      assert View.starts(nil) == []
    end

    test "a waiting start card shows under its topic and opens the start card popup", %{ids: ids} do
      prev = Application.get_env(:polianka, :test_web_read)
      Application.put_env(:polianka, :test_web_read, __MODULE__.CardsRead)

      :persistent_term.put({__MODULE__, :asks}, [
        %{
          "id" => "a_start1",
          "topic" => ids.topic,
          "status" => "open",
          "takeaway" => "start reviewer?",
          "access" => %{"op" => "start", "session_name" => "reviewer"}
        }
      ])

      on_exit(fn ->
        :persistent_term.erase({__MODULE__, :asks})

        if prev,
          do: Application.put_env(:polianka, :test_web_read, prev),
          else: Application.delete_env(:polianka, :test_web_read)
      end)

      lv = open_table(user())
      send(lv.pid, :tbl_pics)
      html = render_async(lv)
      assert html =~ ~s(id="s:start-a_start1")
      assert html =~ "start reviewer?"
      assert html =~ ~s(data-pop="/frag/start/a_start1?topic=#{ids.topic}")
      assert html =~ ~s(data-fly="s:start-a_start1")
      render_hook(lv, "layout", %{"items" => [%{"id" => "s:start-a_start1", "x" => 5, "y" => 6}]})
      assert_reply(lv, %{ok: true})
    end
  end

  describe "open card data" do
    test "Card.data reads approach, choices with Lili's pick, knots oldest first and related names" do
      row = %{
        "approach" => %{"trying" => "pixel art", "next" => "try oils", "ruled_out" => "felt"},
        "brief" => "paint the table",
        "briefs" => [%{"text" => "paint the table", "by" => "lili"}, %{"text" => "paint", "by" => "agent"}],
        "choices" => [
          %{
            "cid" => "ch1",
            "text" => "colour",
            "options" => ["brown", "green", 3],
            "chosen" => "green",
            "picked" => %{"option" => "brown"}
          },
          %{"cid" => "ch2", "text" => "bad", "options" => []},
          "junk"
        ],
        "switches" => [%{"was" => "b", "now" => "c", "at" => 2_000_000_000_000}, %{"was" => "a", "now" => "b"}],
        "related" => ["s_tbl_ask", "s_gone", 7]
      }

      d = PoliankaWeb.TableLive.Card.data(row, %{"s_tbl_ask" => "asker"})
      assert {d.trying, d.next, d.ruled_out, d.brief} == {"pixel art", "try oils", "felt", "paint the table"}
      assert [%{cid: "ch1", options: ["brown", "green"], chosen: "brown", by_lili: true}] = d.choices
      assert [%{now: "b"}, %{now: "c"}] = d.knots
      assert [%{name: "asker", here: true}, %{name: "s_gone", here: false}] = d.related
      assert [%{by: "lili", was: "paint", now: "paint the table"}, %{by: "agent", was: nil}] = d.changes
    end

    test "the open card shows trying, choices, knots and related; a pick goes to that session", %{ids: ids} do
      prev = Application.get_env(:polianka, :test_web_read)
      prev_a = Application.get_env(:polianka, :test_web_actions)
      Application.put_env(:polianka, :test_web_read, __MODULE__.CardsRead)
      Application.put_env(:polianka, :test_web_actions, __MODULE__.PickActions)
      Process.register(self(), :table_pick_test)

      :persistent_term.put({__MODULE__, :rows}, [
        %{
          "sid" => ids.child,
          "approach" => %{"trying" => "a wood table", "next" => "knots"},
          "choices" => [
            %{"cid" => "ch1", "text" => "wood colour", "options" => ["brown", "green"], "chosen" => "green"}
          ],
          "switches" => [%{"was" => "felt", "now" => "wood", "why" => "Lili", "at" => 1_700_000_000_000}],
          "related" => ["s_tbl_ask"]
        }
      ])

      on_exit(fn ->
        :persistent_term.erase({__MODULE__, :rows})
        restore(:test_web_read, prev)
        restore(:test_web_actions, prev_a)
      end)

      lv = open_table(user())
      send(lv.pid, :tbl_pics)
      html = render_async(lv)
      assert html =~ "a wood table"
      assert html =~ "Choices made for you"
      assert html =~ ~r/<button[^>]*class="on"[^>]*phx-value-opt="green"/s
      assert html =~ ~s(data-knots="1700000000000")
      assert html =~ ~s(data-fly="s:s_tbl_ask")
      assert html =~ "Approach changes"

      assert render_click(lv, "pick", %{"sid" => ids.child, "cid" => "ch1", "opt" => "brown"})
      assert_receive {:picked, "s_tbl_w", "ch1", "brown"}
      render_click(lv, "pick", %{"sid" => "s_elsewhere", "cid" => "ch1", "opt" => "brown"})
      refute_receive {:picked, "s_elsewhere", _, _}, 100
    end
  end

  defp restore(k, nil), do: Application.delete_env(:polianka, k)
  defp restore(k, v), do: Application.put_env(:polianka, k, v)

  defmodule PickActions do
    @moduledoc false
    def pick_choice(sid, cid, opt, _opts) do
      send(:table_pick_test, {:picked, sid, cid, opt})
      {:ok, "cmd"}
    end
  end

  defmodule CardsRead do
    @moduledoc false
    def table(_tid, "session_cards"), do: {:ok, :persistent_term.get({PoliankaWeb.TableTest, :rows}, [])}
    def table(_tid, "results"), do: {:ok, :persistent_term.get({PoliankaWeb.TableTest, :results}, [])}
    def table(_tid, "attachments"), do: {:ok, :persistent_term.get({PoliankaWeb.TableTest, :attachments}, [])}
    def table(_tid, "asks"), do: {:ok, :persistent_term.get({PoliankaWeb.TableTest, :asks}, [])}
    def table(_tid, _), do: {:ok, []}
  end
end
