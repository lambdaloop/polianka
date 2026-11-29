defmodule Polianka.Edge.Runtime.RootsReview do
  @moduledoc """
  Reviewer settlement for the edge runtime (G45/C28, TS resultsrt.ts onChildSettled): a reviewer session's
  turn ended, its report.json is read off the runtime and Review.Reviewer's plan is applied to the result
  (nudge, finish, review, post, root note, kill). Split out of Roots, which delegates the public entry points.
  """
  import Polianka.Edge.Runtime.Mirror, only: [row: 2]
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Commands
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Jcode.Effort
  alias Polianka.Review.Reviewer
  alias Polianka.Root.Text, as: RootText

  # G45/C28 (TS resultsrt.ts onChildSettled): a reviewer's turn ended; read its report and apply Review.Reviewer's plan
  @doc false
  def review_settled(st, sid, outcome) do
    case row(st, sid) do
      %{"review" => %{}} = s ->
        # the report is read from the checkout (NFS), off the runtime
        job = fn -> read_report(Roots.host_repo(st, s) || "", s["name"] || sid) end
        Roots.io_then(st, s["topic"], {:review_settled, sid, outcome}, job, 30_000, {:review_settled, sid, outcome})

      _ ->
        st
    end
  end

  defp read_report(repo, name) do
    with {:ok, b} <- File.read(Path.join([repo, "dev", "sessions", name, "report.json"])),
         {:ok, m} <- JSON.decode(b) do
      m
    else
      _ -> nil
    end
  end

  @doc false
  def review_report(st, sid, outcome, res) do
    rep = if is_map(res), do: res

    with %{"review" => %{} = info} = s <- row(st, sid) do
      rec = %{
        "id" => sid,
        "name" => s["name"] || sid,
        "model" => s["model"],
        "thinking" => s["thinking"] || Effort.planned(s["model"])
      }

      case Reviewer.settled(info, rec, outcome, rep, RootText.iso(System.os_time(:millisecond))) do
        :ignore ->
          st

        {info2, actions} ->
          st = if info2, do: Runtime.update(st, sid, %{"review" => info2}), else: st
          Enum.reduce(actions, st, &review_action(&2, s, info, &1))
      end
    else
      _ -> st
    end
  end

  @doc false
  def review_action(st, s, info, act) do
    topic = s["topic"]

    res =
      Enum.find(Roots.results_of(st, topic), &(is_map(&1) and &1["id"] == info["result"])) ||
        %{"id" => info["result"], "node" => info["node"]}

    owner = %{"id" => res["node"] || info["node"], "topic" => topic}
    apply_action(act, st, s, info, res, owner)
  end

  defp apply_action({:nudge, text}, st, s, _info, _res, _owner), do: act_nudge(st, s, text)
  defp apply_action({:finish, state}, st, _s, info, res, owner), do: act_finish(st, info, res, owner, state)
  defp apply_action({:review, review}, st, s, _info, res, owner), do: act_review(st, s, res, owner, review)
  defp apply_action({:post, takeaway, md}, st, s, _info, res, _owner), do: act_post(st, s, res, takeaway, md)
  defp apply_action({:root, text}, st, s, _info, _res, _owner), do: act_root(st, s, text)
  defp apply_action({:kill, why}, st, s, _info, _res, _owner), do: act_kill(st, s, why)
  defp apply_action(_act, st, _s, _info, _res, _owner), do: st

  defp act_nudge(st, s, text) do
    m = Runtime.mod(st)
    Runtime.run(st, fn -> m.send_message(s["id"], text) end)
    st
  end

  defp act_finish(st, info, res, owner, state) do
    r = Reviewer.finish(res, info["req"], state)

    Runtime.publish(st, owner, "result.updated", %{
      "result" => res["id"],
      "patch" => %{"review_requests" => r["review_requests"] || []}
    })

    st
  end

  defp act_review(st, s, res, owner, review) do
    review = Map.put(review, "status_after", res["status"])

    Runtime.publish(st, owner, "result.reviewed", %{
      "result" => res["id"],
      "status" => res["status"],
      "review" => review,
      "takeaway" => "reviewer #{s["name"]}: #{review["verdict"]}"
    })

    st
  end

  defp act_post(st, s, res, takeaway, md) do
    root = Roots.topic_root(st, s["topic"])
    by = if md, do: s, else: root || s

    post =
      reject_nil(%{
        "id" => "p_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
        "node" => by["id"],
        "takeaway" => takeaway,
        "text" => md,
        "level" => "fyi",
        "links" => if(md, do: %{"result" => res["id"]}, else: %{}),
        "created_at" => RootText.iso(System.os_time(:millisecond)),
        "attachments" => []
      })

    Runtime.publish(st, by, "post.created", post)
    st
  end

  defp act_root(st, s, text) do
    m = Runtime.mod(st)

    if (root = Roots.topic_root(st, s["topic"])) && Roots.live?(st, root["id"]),
      do: Runtime.run(st, fn -> m.send_message(root["id"], text) end)

    st
  end

  defp act_kill(st, s, why) do
    st
    |> Runtime.update(s["id"], %{"review" => nil})
    |> then(&elem(Commands.run("kill", %{"session" => s["id"], "reason" => why, "actor" => "system"}, &1), 1))
  end
end
