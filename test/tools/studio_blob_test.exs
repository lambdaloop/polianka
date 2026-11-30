defmodule Polianka.Tools.StudioBlobTest do
  # a studio version's posted files keep their blob, so the report can open them (also with no edge reachable)
  use ExUnit.Case, async: false
  alias Polianka.{Blobs, Config}
  alias Polianka.Tools.Files

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {:ok, s} =
      Polianka.EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    Config.put_test(:test_blob_store, s)
    on_exit(fn -> Config.delete_test(:test_blob_store) end)

    me = self()
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    n = :counters.new(1, [])

    ctx = %{
      session_id: "s1",
      topic: "t1",
      repo: repo,
      cwd: repo,
      emit: fn type, node, payload, take -> send(me, {:ev, type, node, payload, take}) end,
      new_id: fn ->
        :counters.add(n, 1, 1)
        "id#{:counters.get(n, 1)}"
      end,
      now: fn -> "2026-11-22T00:00:00Z" end
    }

    {:ok, ctx: ctx, repo: repo, store: s}
  end

  defp posted_attachments do
    receive do
      {:ev, "post.created", _n, p, _} -> p["attachments"]
    after
      0 -> flunk("no post.created event")
    end
  end

  defp sha(b), do: :crypto.hash(:sha256, b) |> Base.encode16(case: :lower)

  test "a studio version's posted file carries blob, bytes and mime, and the bytes are stored", %{
    ctx: ctx,
    repo: repo,
    store: s
  } do
    body = "# Outline\n\nhello\n"
    File.write!(Path.join(repo, "draft.md"), body)

    assert {:ok, %{"details" => %{"v" => 1}}} =
             Files.call(ctx, "hub_studio", %{"set" => "outline", "path" => "draft.md"})

    [att] = posted_attachments()
    assert att["blob"] == "sha256:" <> sha(body)
    assert att["bytes"] == byte_size(body)
    assert att["mime"] == "text/markdown"
    assert att["name"] == "v1.md"
    assert att["local_path"] =~ ~r{studio/outline/v1\.md$}
    assert {:ok, ^body} = Blobs.get(sha(body), store: s)
  end

  test "a studio post still goes out, without blob, when the blob upload fails", %{
    ctx: ctx,
    repo: repo
  } do
    failing = Map.put(ctx, :put_blob, fn _bytes -> {:error, :store_unreachable} end)
    File.write!(Path.join(repo, "draft.md"), "hello\n")

    assert {:ok, %{"details" => %{"v" => 1}}} =
             Files.call(failing, "hub_studio", %{"set" => "intro", "path" => "draft.md"})

    [att] = posted_attachments()
    refute Map.has_key?(att, "blob")
    assert att["local_path"] =~ ~r{studio/intro/v1\.md$}
  end

  test "a studio post still goes out, without blob, when the hub blob store is down", %{
    ctx: ctx,
    repo: repo
  } do
    Config.put_test(:test_blob_store, :no_such_event_store)
    File.write!(Path.join(repo, "draft.md"), "hello\n")

    assert {:ok, %{"details" => %{"v" => 1}}} =
             Files.call(ctx, "hub_studio", %{"set" => "outline", "path" => "draft.md"})

    [att] = posted_attachments()
    refute Map.has_key?(att, "blob")
    assert att["local_path"] =~ ~r{studio/outline/v1\.md$}
  end
end
