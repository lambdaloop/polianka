defmodule PoliankaWeb.BrowserChecksTest do
  @moduledoc """
  Runs scripts/web_checks.py (named playwright cases) against a real HTTP endpoint on a temp store
  seeded with PoliankaWeb.Fixtures. Needs the pixi `web` env and its Chromium, so it is `:browser`
  (excluded by default): `mix test test/web/browser_checks_test.exs --include browser`.
  """
  use ExUnit.Case, async: false
  @moduletag :browser
  @moduletag timeout: 300_000

  alias PoliankaWeb.Fixtures

  setup_all do
    {:ok, l} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(l)
    :gen_tcp.close(l)

    Fixtures.start_core()
    ids = Fixtures.seed_topic(transcript: 12, child_status: "working")
    Polianka.Config.put_test(:autologin, "lili")

    Application.put_env(
      :polianka,
      PoliankaWeb.Endpoint,
      Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
        secret_key_base: String.duplicate("k", 64),
        server: true,
        http: [ip: {127, 0, 0, 1}, port: port]
      )
    )

    unless Process.whereis(PoliankaWeb.Endpoint), do: start_supervised!(PoliankaWeb.Endpoint)
    on_exit(fn -> Polianka.Config.delete_test(:autologin) end)
    {:ok, ids: ids, url: "http://127.0.0.1:#{port}"}
  end

  test "web_checks.py cases pass", %{ids: ids, url: url} do
    script = System.get_env("PE_BROWSER_SCRIPT") || Path.expand("../../scripts/web_checks.sh", __DIR__)

    {out, code} =
      System.cmd("bash", [script, url, ids.child, ids.topic],
        stderr_to_stdout: true,
        env: [{"AWS_SECRET_ACCESS_KEY", nil}]
      )

    IO.puts(out)
    assert code == 0, out
    refute out =~ "FAIL "
  end
end
