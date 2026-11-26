defmodule PoliankaWeb.PagesBTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Read.PagesB
  alias PoliankaWeb.PagesB, as: L

  @endpoint PoliankaWeb.Endpoint
  @sha String.duplicate("a", 64)
  @old String.duplicate("b", 64)

  defmodule Src do
    @rs %{
      "r1" => %{
        "id" => "r1",
        "topic" => "t1",
        "title" => "base",
        "series" => "s",
        "created_at" => "2026-11-20T00:00:00Z",
        "metrics" => %{"acc" => %{"value" => 0.5}, "loss" => %{"value" => 2.0, "better" => "lower"}},
        "provenance" => %{"commit" => "aaa", "params" => %{"lr" => 1}},
        "status" => "accepted",
        "key" => true
      },
      "r2" => %{
        "id" => "r2",
        "topic" => "t1",
        "title" => "new",
        "series" => "s",
        "created_at" => "2026-11-21T00:00:00Z",
        "metrics" => %{"acc" => %{"value" => 0.75}, "loss" => %{"value" => 1.0, "better" => "lower"}},
        "provenance" => %{"commit" => "bbb", "params" => %{"lr" => 1}},
        "status" => "rejected",
        "key" => true
      },
      "r3" => %{
        "id" => "r3",
        "topic" => "t1",
        "title" => "other",
        "series" => "s",
        "created_at" => "2026-11-22T00:00:00Z",
        "metrics" => %{"acc" => 0.6},
        "status" => "proposed"
      }
    }
    def result(id, _), do: if(r = @rs[id], do: {:ok, r}, else: {:error, :not_found})
    def topics(_), do: {:ok, [%{id: "t1"}]}
    def table("t1", "results", _), do: {:ok, Map.values(@rs)}

    def table("t1", "sessions", _),
      do:
        {:ok,
         [
           %{"started_at" => "2026-11-22T01:00:00Z", "cost_usd" => 1.25},
           %{"created_at" => "2026-11-21T01:00:00Z", "model" => "m", "cost_usd" => 1}
         ]}

    def table("t1", "asks", _), do: {:ok, [%{"created_at" => "2026-11-22T00:00:00Z", "status" => "open"}]}
    def table(_, _, _), do: {:ok, []}

    def blob(s) do
      cond do
        s == String.duplicate("a", 64) -> {:ok, Application.get_env(:polianka, :pagesb_blob, "")}
        s == String.duplicate("b", 64) -> {:ok, "the quick fox"}
        true -> {:error, :not_found}
      end
    end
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
    dir = Path.join(System.tmp_dir!(), "pagesb-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = Application.get_env(:polianka, :data_dir)
    Polianka.Config.put_test(:data_dir, dir)
    Polianka.Config.put_test(:test_pagesb_src, Src)

    on_exit(fn ->
      if old, do: Polianka.Config.put_test(:data_dir, old), else: Polianka.Config.delete_test(:data_dir)
      for k <- [:test_pagesb_src, :test_pagesb_cmd, :pagesb_blob], do: Application.delete_env(:polianka, k)
      File.rm_rf(dir)
    end)

    {:ok, dir: dir, conn: Plug.Test.init_test_session(build_conn(), user: "lili", live_socket_id: "x")}
  end

  # row 21
  test "compare: best and deltas, differing provenance, near", %{conn: conn} do
    {:ok, c} = PagesB.compare(["r1", "r2"])
    acc = Enum.find(c.metrics, &(&1.name == "acc"))
    assert [%{best: false, delta: d0}, %{best: true, delta: 0.25}] = acc.cells
    assert d0 == 0
    assert Enum.find(c.metrics, &(&1.name == "loss")).cells |> Enum.map(& &1.best) == [false, true]
    assert Enum.find(c.prov, &(&1.key == "commit")).differs
    refute Enum.find(c.params, &(&1.key == "lr")).differs
    assert PagesB.similar("r1") == ["r3"]
    assert {:error, _} = PagesB.compare(["r1"])

    {:ok, _v, html} = live_isolated(conn, L.CompareLive, session: %{})
    assert html =~ "Compare needs"
    html = render(elem(live_with(conn, L.CompareLive, %{"r" => "r1,r2"}), 1))
    assert html =~ "m-acc" and html =~ "best" and html =~ "+0.25" and html =~ "commit"
  end

  # row 22
  test "metrics: daily series and snapshot", %{conn: conn} do
    {:ok, m} = PagesB.metrics("topic:t1", 3, ~D[2026-11-22])
    assert m.days == ["2026-11-20", "2026-11-21", "2026-11-22"]
    assert m.series["2026-11-22"]["sessions_started"] == 1
    assert m.series["2026-11-20"]["results_created"] == 1
    snap = Map.new(m.snapshot)

    assert snap["inbox_open"] == 1 and snap["missing_model"] == 1 and snap["cost_usd"] == 2.25 and
             snap["key_result_reject_share"] == 0.5

    html = render(elem(live_with(conn, L.MetricsLive, %{"scope" => "topic:t1", "days" => "7"}), 1))
    assert html =~ "inbox_open" and html =~ "topic:t1" and html =~ "sessions_started"
  end

  # row 24
  test "evals list and report", %{conn: conn, dir: dir} do
    d = Path.join([dir, "evals", "t1", "run-1"])
    File.mkdir_p!(d)
    File.write!(Path.join(d, "meta.json"), ~s({"feature":"retrieval"}))
    File.write!(Path.join(d, "metrics.json"), ~s({"f1":0.9}))
    File.write!(Path.join(d, "report.md"), "# Eval report\n\nall good")
    assert [%{run_id: "run-1", feature: "retrieval"}] = PagesB.evals()
    assert {:error, :not_found} = PagesB.eval("t1", "..")
    html = render(elem(live_with(conn, L.EvalsLive, %{}), 1))
    assert html =~ "retrieval" and html =~ "f1 0.9"
    html = render(elem(live_with(conn, L.EvalsLive, %{"topic" => "t1", "run" => "run-1"}), 1))
    assert html =~ "<h1>Eval report</h1>" or html =~ "Eval report"
    assert render(elem(live_with(conn, L.EvalsLive, %{"topic" => "t1", "run" => "nope"}), 1)) =~ "No such eval run"
  end

  # row 30
  test "diff: unified classes, cap, word diff", %{conn: conn} do
    assert {[{"meta", _}, {"hunk", _}, {"del", _}, {"add", _}, {"ctx", _}], 5} =
             PagesB.diff_lines("--- a\n@@ -1 +1 @@\n-x\n+y\n z\n")

    {l, n} = PagesB.diff_lines(Enum.map_join(1..5_010, "\n", &"+#{&1}"))
    assert length(l) == 5_000 and n == 5_010
    assert %{added: 1, removed: 1, same: false} = PagesB.word_diff("the quick fox", "the slow fox")
    assert PagesB.word_diff("a b", "a b").same

    Application.put_env(:polianka, :pagesb_blob, "--- a\n+++ b\n-old\n+new\n")
    html = render(elem(live_with(conn, L.DiffLive, %{"sha" => @sha}), 1))
    assert html =~ ~s(class="d-add") and html =~ ~s(class="d-del")
    Application.put_env(:polianka, :pagesb_blob, "the slow fox")
    html = render(elem(live_with(conn, L.DiffLive, %{"sha" => @sha, "vs" => @old}), 1))
    assert html =~ "+1 / −1 words" and html =~ "w-ins"
    assert render(elem(live_with(conn, L.DiffLive, %{"sha" => "zz"}), 1)) =~ "Diff not found"
  end

  # row 23
  test "doc: view, edit, conflict", %{conn: conn} do
    me = self()

    Polianka.Config.put_test(:test_pagesb_cmd, fn nid, op, args, _t ->
      send(me, {op, nid, args})

      case {op, args["text"]} do
        {"doc_get", _} -> {:ok, %{"text" => "# Plan\n\nstep one", "path" => "/w/plan.md", "hash" => "h1"}}
        {"edit_doc", "clash"} -> {:error, %{"error" => "conflict", "detail" => "changed"}}
        {"edit_doc", _} -> {:ok, %{}}
      end
    end)

    assert {:error, %{"error" => "not_found"}} = PoliankaWeb.Actions.PagesB.doc_get("n1", "bogus")
    {:ok, v} = live_with(conn, L.DocLive, %{"nid" => "n1", "doc" => "plan", "ref" => "x"})
    assert_received {"doc_get", "n1", %{"doc" => "plan", "ref" => "x"}}
    assert render(v) =~ "step one" and render(v) =~ "/w/plan.md"
    v |> element("#edit") |> render_click()
    assert render_submit(element(v, "#doc-form"), %{"text" => "clash"}) =~ "changed on the workstation"
    assert render_submit(element(v, "#doc-form"), %{"text" => "new text"}) =~ "Saved."
    assert_received {"edit_doc", "n1", %{"text" => "new text", "base_hash" => "h1"}}
  end

  defp live_with(conn, mod, params) do
    {:ok, v, _} = live_isolated(conn, mod, session: %{"params" => params})
    {:ok, v}
  end
end
