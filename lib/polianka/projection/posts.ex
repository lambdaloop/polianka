defmodule Polianka.Projection.Posts do
  @moduledoc "Reducers for posts, attachments and results (`post.created`, `result.created`)."
  import Polianka.Projection.Util
  alias Polianka.Projection.{Db, Inbox}

  def insert_post(st, ev, post, result_id \\ nil) do
    pid = post["id"]
    node = por(post["node"], ev["node"])

    if not truthy?(pid) or not truthy?(node) do
      st
    else
      st
      |> store_post(ev, post, {pid, node}, result_id)
      |> store_attachments(post, pid)
      |> post_item(ev, post, {pid, node})
    end
  end

  defp store_post(st, ev, post, {pid, node}, result_id) do
    Db.replace(st, "posts", %{
      "id" => pid,
      "node" => node,
      "topic" => ev["topic"],
      "event_rowid" => ev["rowid"],
      "takeaway" => por(post["takeaway"], ev["takeaway"], ""),
      "text" => post["text"],
      "level" => por(post["level"], "fyi"),
      "links" => por(post["links"], %{}),
      "result_id" => result_id,
      "studio" => jd_if(post["studio"]),
      "created_at" => por(post["created_at"], ev["ts"])
    })
  end

  defp store_attachments(st, post, pid) do
    st = Db.delete_where(st, "attachments", &(&1["post"] == pid))

    (por(post["attachments"], []) || [])
    |> Enum.with_index()
    |> Enum.reduce(st, fn {a, i}, st -> store_attachment(st, a, i, pid) end)
  end

  defp store_attachment(st, a, i, pid) do
    blob = bare_sha(a["blob"])
    pb = bare_sha(a["preview_blob"])
    meta = por(a["meta"], %{})
    meta = if truthy?(a["name"]), do: Map.put_new(meta, "name", a["name"]), else: meta

    st =
      Db.replace(st, "attachments", %{
        "post" => pid,
        "idx" => i,
        "blob" => blob,
        "local_path" => a["local_path"],
        "kind" => por(a["kind"], "file"),
        "mime" => a["mime"],
        "bytes" => a["bytes"],
        "caption" => a["caption"],
        "preview_blob" => pb,
        "meta" => meta
      })

    Enum.reduce([blob, pb], st, fn b, st ->
      if truthy?(b),
        do: Db.insert_ignore!(st, "blob_refs", %{"blob" => b, "ref_type" => "post", "ref_id" => pid}),
        else: st
    end)
  end

  defp post_item(st, ev, post, {pid, node}) do
    if post["level"] in ["plan", "scope_change"] do
      {st, _} =
        Inbox.create_item(st, ev,
          source_type: "post",
          source_id: pid,
          subkind: "post:#{post["level"]}",
          takeaway: por(post["takeaway"], ""),
          tier: "fyi",
          protected: false,
          rule: "floor:I15.#{post["level"]}",
          reason: if(post["level"] == "plan", do: "plan before big work", else: "scope changed"),
          node: node
        )

      st
    else
      st
    end
  end

  def post_created(st, ev), do: insert_post(st, ev, ev["payload"])

  def result_created(st, ev) do
    p = ev["payload"]
    res = por(p["result"], %{})
    post = por(p["post"], %{})
    rid = res["id"]

    if truthy?(rid) do
      st = insert_post(st, ev, post, rid)
      st = store_result(st, ev, res, post, rid)
      supersede(st, ev, res, rid)
    else
      st
    end
  end

  defp store_result(st, ev, res, post, rid) do
    status = if res["status"] in [nil, "", "unreviewed", "noted"], do: "accepted", else: res["status"]

    Db.replace(st, "results", %{
      "id" => rid,
      "post" => por(res["post"], post["id"]),
      "node" => por(res["node"], post["node"], ev["node"]),
      "topic" => ev["topic"],
      "claim" => por(res["claim"], ev["takeaway"], ""),
      "key" => bool_int(res["key"]),
      "status" => status,
      "series" => res["series"],
      "metrics" => por(res["metrics"], %{}),
      "confidence" => res["confidence"],
      "provenance" => por(res["provenance"], %{}),
      "supersedes" => res["supersedes"],
      "superseded_by" => res["superseded_by"],
      "review" => jd_if(res["review"]),
      "reviews" => por(res["reviews"], []),
      "review_requests" => por(res["review_requests"], []),
      "thread" => res["thread"],
      "claim_id" => res["claim_id"],
      "detail" => Map.take(res, ~w(label version_kind reason title summary method limitations ruled_out state)),
      "created_at" => por(res["created_at"], ev["ts"]),
      "updated_at" => ev["received_at"]
    })
  end

  defp supersede(st, ev, res, rid) do
    if truthy?(res["supersedes"]) do
      sup = res["supersedes"]
      new_st = if g(Db.get(st, "results", sup), "status") == "rejected", do: "rejected", else: "superseded"

      st
      |> Db.update("results", sup, %{"superseded_by" => rid, "status" => new_st})
      |> Inbox.resolve_item("result", sup, "auto_resolved", "source", "superseded", ev["received_at"])
    else
      st
    end
  end
end
