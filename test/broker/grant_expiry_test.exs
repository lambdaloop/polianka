defmodule Polianka.Broker.GrantExpiryTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker.{Glue, Grants}

  setup do
    path = Path.join(System.tmp_dir!(), "grants_#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    {:ok, path: path}
  end

  test "topic grants never expire: a new grant has no expiry and an old expires_at is not enforced", %{path: path} do
    now = System.os_time(:millisecond)

    gid =
      Glue.create_grant(
        Glue.grant_attrs("s1", %{class: "jobs", pattern: "h: make", topic: "t1"}, now - 25 * 3_600_000),
        path
      )

    refute Grants.load(path)[gid]["expires_at"]
    refute Grants.load(path)[gid]["enforce_expiry"]

    Grants.record(path, %{
      "op" => "created",
      "grant" => "old",
      "class" => "jobs",
      "scope" => %{"pattern" => "h: ls"},
      "expires_at" => "2001-01-01T00:00:00Z"
    })

    ids = for g <- Grants.list(path), do: g["id"]
    assert gid in ids
    assert "old" in ids

    :ok = Glue.revoke_grant(gid, "s1", "t1", path)
    refute gid in for(g <- Grants.list(path), do: g["id"])
  end
end
