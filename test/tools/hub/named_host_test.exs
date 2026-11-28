defmodule Polianka.Tools.Hub.NamedHostTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub.NamedHost

  test "a host is named only as a whole host name" do
    assert NamedHost.named?("upload the file to api.figshare.com please", "api.figshare.com")
    assert NamedHost.named?("push to evil.com.", "evil.com")
    assert NamedHost.named?("Use GitHub.com/lab/repo", "github.com")
    assert NamedHost.named?("remote git@github.com:lab/repo", "github.com")
    refute NamedHost.named?("send it to notevil.com", "evil.com")
    refute NamedHost.named?("send it to evil.com.attacker.net", "evil.com")
    refute NamedHost.named?("send it to my-evil.com", "evil.com")
    refute NamedHost.named?("anything", "")
  end
end
