defmodule Polianka.EdgeLink.WsTlsTest do
  use ExUnit.Case, async: true

  alias Polianka.EdgeLink.WS

  test "a wss connection verifies the server certificate and host name by default" do
    opts = WS.tls_opts("core.example.org", true)
    assert opts[:verify] == :verify_peer
    assert [_ | _] = opts[:cacerts]
    assert opts[:server_name_indication] == ~c"core.example.org"
    assert opts[:customize_hostname_check][:match_fun]
  end

  test "verification is switched off only by an explicit tls_verify: false" do
    assert WS.tls_opts("core.example.org", false) == [verify: :verify_none]
  end

  test "an IP address host sends no SNI but keeps the host name check on" do
    opts = WS.tls_opts("10.1.2.3", true)
    refute Keyword.has_key?(opts, :server_name_indication)
    assert opts[:verify] == :verify_peer
    assert opts[:customize_hostname_check][:match_fun]
  end

  test "an IP wss host whose certificate does not list that address is refused" do
    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: [key: {:rsa, 2048, 65_537}], peer: [key: {:rsa, 2048, 65_537}]},
        client_chain: %{root: [], peer: []}
      })

    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, l} = :ssl.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}] ++ server)
    {:ok, {_, port}} = :ssl.sockname(l)
    acceptor = Task.async(fn -> :ssl.transport_accept(l, 3000) |> then(fn {:ok, s} -> :ssl.handshake(s, 3000) end) end)

    opts = Keyword.put(WS.tls_opts("127.0.0.1", true), :cacerts, client[:cacerts])

    assert {:error, {:tls_alert, {:bad_certificate, detail}}} =
             :ssl.connect(~c"127.0.0.1", port, [:binary, active: false] ++ opts, 3000)

    assert to_string(detail) =~ "hostname_check_failed"

    # the old `:disable` skipped the check: the same certificate was accepted
    open = Keyword.put(opts, :server_name_indication, :disable)
    acceptor2 = Task.async(fn -> :ssl.transport_accept(l, 3000) |> then(fn {:ok, s} -> :ssl.handshake(s, 3000) end) end)
    assert {:ok, c} = :ssl.connect(~c"127.0.0.1", port, [:binary, active: false] ++ open, 3000)
    :ssl.close(c)
    Task.shutdown(acceptor, :brutal_kill)
    Task.shutdown(acceptor2, :brutal_kill)
    :ssl.close(l)
  end
end
