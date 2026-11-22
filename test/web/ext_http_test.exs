defmodule PoliankaWeb.ExtHttpTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.ExtHttp.HostStore
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "pe_exth_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:polianka, HostStore, path: Path.join(dir, "ext_hosts.db"))
    old_dd = Application.get_env(:polianka, :data_dir)
    Application.put_env(:polianka, :data_dir, dir)
    HostStore.reset_rate_limits()

    on_exit(fn ->
      Application.delete_env(:polianka, HostStore)
      if old_dd, do: Application.put_env(:polianka, :data_dir, old_dd), else: Application.delete_env(:polianka, :data_dir)
      File.rm_rf(dir)
    end)

    %{dir: dir, token: HostStore.add_host("box", "box.local")}
  end

  defp call(method, path, body \\ nil, token \\ nil) do
    c = Plug.Test.conn(method, path, body && JSON.encode!(body)) |> Plug.Conn.put_req_header("content-type", "application/json")
    c = if token, do: Plug.Conn.put_req_header(c, "authorization", "Bearer " <> token), else: c
    c = PoliankaWeb.ExtHttp.Router.call(Plug.Parsers.call(c, Plug.Parsers.init(parsers: [:json], json_decoder: JSON)), PoliankaWeb.ExtHttp.Router.init([]))
    {c.status, c.resp_body != "" && JSON.decode!(c.resp_body)}
  end

  test "pairing: start, pending poll, approve, claim token, token works, revoke kills it" do
    {200, s} = call(:post, "/pair/start", %{"host_alias" => "laptop", "hostname" => "lap"})
    assert s["code"] =~ ~r/^[A-Z2-9]{4}-[A-Z2-9]{4}$/ and is_binary(s["poll_secret"]) and s["approve_urls"] != []

    assert {200, %{"state" => "pending"}} = call(:post, "/pair/poll", %{"pair_id" => s["pair_id"], "poll_secret" => s["poll_secret"]})
    assert {404, %{"error" => "not_found"}} = call(:post, "/pair/poll", %{"pair_id" => s["pair_id"], "poll_secret" => "nope"})
    assert {400, %{"error" => "invalid_args"}} = call(:post, "/pair/start", %{"host_alias" => "bad alias!"})

    HostStore.decide(s["code"], true, "web")
    {200, %{"state" => "claimed", "token" => tok, "host_alias" => "laptop"}} = call(:post, "/pair/poll", %{"pair_id" => s["pair_id"], "poll_secret" => s["poll_secret"]})

    assert {200, %{"host" => "laptop", "topics" => _}} = call(:get, "/topics", nil, tok)
    assert {200, %{"revoked" => "laptop"}} = call(:post, "/host/revoke", %{}, tok)
    assert {401, %{"error" => "auth"}} = call(:get, "/topics", nil, tok)
  end

  test "auth required on host routes", %{token: t} do
    assert {401, %{"error" => "auth"}} = call(:get, "/topics")
    assert {401, _} = call(:get, "/projects", nil, "plk_wrong")
    assert {200, %{"host" => "box", "projects" => _}} = call(:get, "/projects", nil, t)
  end

  test "topic rename / archive and session archive rules", %{token: t} do
    ids = Fixtures.seed_topic()
    PoliankaWeb.Read.ensure_topic(ids.topic, 5_000)

    assert {404, %{"error" => "no_such_topic"}} = call(:post, "/topics/t_nope/rename", %{"name" => "x"}, t)
    assert {400, %{"error" => "empty_name"}} = call(:post, "/topics/#{ids.topic}/rename", %{"name" => "!!"}, t)
    assert {200, %{"name" => "my-new-name", "slug_changed" => true}} = call(:post, "/topics/#{ids.topic}/rename", %{"name" => "My New Name"}, t)

    assert {409, %{"error" => "manager_cannot_archive"}} = call(:post, "/sessions/#{ids.root}/archive", %{}, t)
    assert {409, %{"error" => "live_session"}} = call(:post, "/sessions/#{ids.child}/archive", %{}, t)
    assert {404, %{"error" => "no_such_session"}} = call(:post, "/sessions/s_nope/archive", %{}, t)

    assert {200, %{"archived" => true}} = call(:post, "/topics/#{ids.topic}/archive", %{}, t)
    assert {200, %{"archived" => false}} = call(:post, "/topics/#{ids.topic}/unarchive", %{}, t)
  end

  test "eval upload validates and writes files", %{token: t, dir: dir} do
    assert {400, %{"detail" => "run_id/topic"}} = call(:put, "/evals/r1", %{"topic" => "Bad Topic"}, t)
    assert {200, %{"ok" => true, "path" => "evals/proj/r1"}} = call(:put, "/evals/r1", %{"topic" => "proj", "report_md" => "# hi", "metrics" => %{"a" => 1}}, t)
    assert File.read!(Path.join(dir, "evals/proj/r1/report.md")) == "# hi"
  end
end
