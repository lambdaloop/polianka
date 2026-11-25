defmodule Polianka.Broker.GrantExpiryTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker.{Glue, Grants}

  setup do
    path = Path.join(System.tmp_dir!(), "grants_#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    {:ok, path: path}
  end

  test "a new topic grant expires after 24 h, an older one without enforce_expiry does not", %{path: path} do
    now = System.os_time(:millisecond)
    gid = Glue.create_grant(Glue.grant_attrs("s1", %{class: "jobs", pattern: "h: make", topic: "t1"}, now - 25 * 3_600_000), path)
    assert Grants.load(path)[gid]["expires_at"]

    Grants.record(path, %{"op" => "created", "grant" => "old", "class" => "jobs", "scope" => %{"pattern" => "h: ls"},
                          "expires_at" => "2001-01-01T00:00:00Z"})

    ids = for g <- Grants.list(path), do: g["id"]
    assert "old" in ids
    refute gid in ids

    fresh = Glue.create_grant(Glue.grant_attrs("s1", %{class: "jobs", pattern: "h: make2", topic: "t1"}), path)
    assert fresh in (for g <- Grants.list(path), do: g["id"])
  end
end
