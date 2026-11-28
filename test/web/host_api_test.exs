defmodule PoliankaWeb.HostApiTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.ExtHttp.{HostStore, Ops}
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Fixtures.tmp_dir!("pe_hostapi")
    Application.put_env(:polianka, HostStore, path: Path.join(dir, "ext_hosts.db"))
    old_dd = Application.get_env(:polianka, :data_dir)
    Polianka.Config.put_test(:data_dir, dir)
    HostStore.reset_rate_limits()

    on_exit(fn ->
      Application.delete_env(:polianka, HostStore)

      if old_dd,
        do: Polianka.Config.put_test(:data_dir, old_dd),
        else: Polianka.Config.delete_test(:data_dir)

      File.rm_rf(dir)
    end)

    %{dir: dir, token: HostStore.add_host("box", "box.local")}
  end

  defp call(method, path, body \\ nil, token \\ nil) do
    c =
      Plug.Test.conn(method, path, body && JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")

    c = if token, do: Plug.Conn.put_req_header(c, "authorization", "Bearer " <> token), else: c
    c = Plug.Parsers.call(c, Plug.Parsers.init(parsers: [:json], json_decoder: JSON))
    c = PoliankaWeb.Router.call(c, PoliankaWeb.Router.init([]))

    {c.status,
     c.resp_body != "" &&
       case JSON.decode(c.resp_body) do
         {:ok, j} -> j
         _ -> c.resp_body
       end}
  end

  test "pairing over /api/pair: start, pending poll, approve, claim token" do
    {200, s} = call(:post, "/api/pair/start", %{"host_alias" => "laptop", "hostname" => "lap"})
    assert s["code"] =~ ~r/^[A-Z2-9]{4}-[A-Z2-9]{4}$/ and is_binary(s["poll_secret"]) and s["approve_urls"] != []

    assert {200, %{"state" => "pending"}} =
             call(:post, "/api/pair/poll", %{"pair_id" => s["pair_id"], "poll_secret" => s["poll_secret"]})

    assert {404, %{"error" => "not_found"}} =
             call(:post, "/api/pair/poll", %{"pair_id" => s["pair_id"], "poll_secret" => "nope"})

    assert {400, %{"error" => "invalid_args"}} = call(:post, "/api/pair/start", %{"host_alias" => "bad alias!"})

    HostStore.decide(s["code"], true, "web")

    {200, %{"state" => "claimed", "token" => tok, "host_alias" => "laptop"}} =
      call(:post, "/api/pair/poll", %{"pair_id" => s["pair_id"], "poll_secret" => s["poll_secret"]})

    assert HostStore.check(tok) == {:ok, "laptop"}
  end

  test "blob and evals need a host token", %{token: t} do
    assert {401, %{"error" => "auth"}} = call(:get, "/api/blob/abc")
    assert {401, _} = call(:put, "/api/evals/r1", %{"topic" => "p"}, "plk_wrong")
    assert {401, _} = call(:put, "/api/evals/r1", %{"topic" => "p"})
    refute match?({401, _}, call(:get, "/api/blob/abc", nil, t))
  end

  test "topic archive and unarchive", _ do
    ids = Fixtures.seed_topic()
    PoliankaWeb.Read.ensure_topic(ids.topic, 5_000)
    assert {:error, 404, %{"error" => "no_such_topic"}} = Ops.archive_topic("t_nope", nil, "human", "web")
    assert {:ok, %{"archived" => true}} = Ops.archive_topic(ids.topic, true, "human", "web")
    assert {:ok, %{"archived" => false}} = Ops.unarchive_topic(ids.topic, "human", "web")
  end

  test "an unreadable session table is an error, not an empty list of live sessions" do
    assert {:error, 503, %{"error" => "sessions_unreadable"}} = Ops.live_from({:error, :timeout})

    assert {:ok, [%{"name" => "b"}]} =
             Ops.live_from({:ok, [%{"name" => "a", "status" => "done"}, %{"name" => "b", "status" => "working"}]})
  end

  test "eval upload validates and writes files", %{token: t, dir: dir} do
    assert {400, %{"detail" => "run_id/topic"}} = call(:put, "/api/evals/r1", %{"topic" => "Bad Topic"}, t)

    assert {200, %{"ok" => true, "path" => "evals/proj/r1"}} =
             call(:put, "/api/evals/r1", %{"topic" => "proj", "report_md" => "# hi", "metrics" => %{"a" => 1}}, t)

    assert File.read!(Path.join(dir, "evals/proj/r1/report.md")) == "# hi"
  end
end
