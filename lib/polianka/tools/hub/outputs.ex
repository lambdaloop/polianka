defmodule Polianka.Tools.Hub.Outputs do
  @moduledoc "Report outputs block: results, posts, asks, actions and commits of one session."
  alias Polianka.Tools.Hub.{Lookup, Report}
  alias Polianka.Projection.Db

  def of(ctx, sid) do
    # reports.ts outputsOf: result heads with their supersede chain collapsed under them; posts
    # not tied to a result; asks; actions (intents); commits (the report's commits block)
    by_ts = &Enum.sort_by(&1, fn r -> to_string(r["created_at"] || r["began_at"] || "") end)
    rs = Lookup.where_of_session(ctx, "results", sid, &(&1["node"] == sid or &1["session"] == sid)) |> by_ts.()
    doc = Lookup.get(ctx, "reports", sid)["report"] || %{}

    %{
      "results" => output_results(rs),
      "posts" => output_posts(ctx, sid, rs, by_ts),
      "asks" => output_asks(ctx, sid, by_ts),
      "actions" => output_actions(ctx, sid, by_ts),
      "commits" => output_commits(doc)
    }
  end

  defp output_results(rs) do
    by_id = Map.new(rs, &{&1["id"], &1})

    older = fn r ->
      Stream.unfold(r["supersedes"], fn c -> if c && Map.has_key?(by_id, c), do: {c, by_id[c]["supersedes"]} end)
      |> Enum.reduce_while([], fn c, acc -> if c in acc or c == r["id"], do: {:halt, acc}, else: {:cont, acc ++ [c]} end)
    end

    under = rs |> Enum.flat_map(older) |> MapSet.new()

    rs
    |> Enum.reject(&MapSet.member?(under, &1["id"]))
    |> Enum.map(
      &%{
        "id" => &1["id"],
        "claim" => &1["claim"],
        "key" => &1["key"] == 1 or &1["key"] == true,
        "status" => &1["status"],
        "older" => older.(&1)
      }
    )
  end

  defp output_posts(ctx, sid, rs, by_ts) do
    result_posts = MapSet.new(Enum.map(rs, & &1["post"]))
    atts = fn pid -> length(Db.where(ctx.proj, "attachments", &(&1["post"] == pid))) end

    Lookup.where_of_session(ctx, "posts", sid, &Report.loose_post?(&1, sid, result_posts))
    |> by_ts.()
    |> Enum.map(
      &%{
        "id" => &1["id"],
        "takeaway" => trunc(to_string(&1["takeaway"] || ""), 200),
        "level" => to_string(&1["level"] || "fyi"),
        "attachments" => atts.(&1["id"])
      }
    )
  end

  defp output_asks(ctx, sid, by_ts) do
    Lookup.where_of_session(ctx, "asks", sid, &(&1["session"] == sid or &1["node"] == sid))
    |> by_ts.()
    |> Enum.map(fn a ->
      ans =
        case a["answer"] do
          %{} = m -> m["option"] || m["text"]
          x -> x
        end

      %{
        "id" => a["id"],
        "takeaway" => trunc(to_string(a["takeaway"] || ""), 200),
        "status" => a["status"] || "open",
        "answer" =>
          case a["status"] do
            "answered" -> trunc(to_string(ans || ""), 200)
            "cancelled" -> to_string(a["cancel_reason"] || "")
            _ -> nil
          end
      }
    end)
  end

  defp output_actions(ctx, sid, by_ts) do
    Lookup.where_of_session(ctx, "intents", sid, &(&1["node"] == sid))
    |> by_ts.()
    |> Enum.map(
      &%{
        "id" => &1["id"],
        "action" => to_string(&1["action"] || "action"),
        "outcome" => &1["outcome"] && to_string(&1["outcome"])
      }
    )
  end

  defp output_commits(doc) do
    (doc["blocks"] || [])
    |> Enum.filter(&(&1["kind"] == "commits"))
    |> Enum.flat_map(&List.wrap(&1["items"]))
    |> Enum.map(fn
      %{"sha" => s} = i when is_binary(s) ->
        %{"sha" => s, "msg" => i["msg"] || ""}

      s when is_binary(s) ->
        case String.split(s, " ", parts: 2) do
          [h, m] -> %{"sha" => h, "msg" => m}
          [h] -> %{"sha" => h, "msg" => ""}
        end

      _ ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(&String.slice(&1["sha"], 0, 7))
  end

  defp trunc(s, n) when is_binary(s), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)
  defp trunc(s, n), do: trunc(to_string(s || ""), n)
end
