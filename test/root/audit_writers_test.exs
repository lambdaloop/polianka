defmodule Polianka.Root.AuditWritersTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.AuditScan

  @repo "/groups/karashchuk/home/karashchukl/projects/pi/jcode"
  @paths ["crates/jcode-base/src/prompt/system_prompt.md", "crates/jcode-tool-core/src/lib.rs"]

  # audit-MWTR593L-WVWOX: intent-phrasing-prompt (write jcode/**, commit) had ended, so it was not in
  # the live registry; its granted access from the topic's session row must still cover its edits
  test "an ended session's absolute write glob covers its edits" do
    row = %{
      "id" => "s_01m8533xhybpv0145mmcatqsnq",
      "name" => "intent-phrasing-prompt",
      "cwd" => @repo,
      "access" => %{"write" => [@repo <> "/**"], "commit" => true}
    }

    roots = Polianka.Access.writable(Polianka.Access.of_row(row))
    w = AuditScan.writers([%{"id" => row["id"], "name" => row["name"], "roots" => roots}], @repo)
    assert AuditScan.unauthorized(@paths, w) == []
  end

  test "absolute glob, plain dir and relative-to-repo forms all cover" do
    for root <- [@repo <> "/**", @repo, @repo <> "/crates", "/groups/karashchuk/home/karashchukl/projects/pi"] do
      w = AuditScan.writers([%{"id" => "s", "roots" => [root]}], @repo)
      assert AuditScan.unauthorized(@paths, w) == [], inspect(root)
    end
  end

  test "changes no session may write still open the card" do
    w = AuditScan.writers([%{"id" => "s", "roots" => [@repo <> "/docs", "/elsewhere/**"]}], @repo)
    assert AuditScan.unauthorized(@paths, w) == @paths
  end
end
