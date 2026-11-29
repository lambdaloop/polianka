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

  test "an IP address host turns SNI off" do
    assert WS.tls_opts("10.1.2.3", true)[:server_name_indication] == :disable
  end
end
