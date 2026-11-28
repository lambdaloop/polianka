defmodule Polianka.Edge.Commands.Review do
  @moduledoc "Pure part of the `review_result` / `request_review` family (step 10)."
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  alias Polianka.Edge.Commands.Lifecycle
  alias Polianka.Edge.Commands.Review
  alias Polianka.Edge.Effects
  alias Polianka.Root.Text, as: RootText
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Roots

  @doc "The text to deliver to the owner of a reviewed result, or nil when the command carries none."
  @spec delivery(map) :: {String.t(), String.t()} | nil
  def delivery(c) do
    a = c["args"] || %{}
    if is_binary(a["deliver"]) and is_binary(a["owner"]), do: {a["owner"], a["deliver"]}
  end

  @doc "Reply of review_result."
  @spec result_reply(map, boolean) :: map
  def result_reply(c, delivered?),
    do: %{"result" => get_in(c, ["args", "result"]), "fact" => get_in(c, ["args", "fact"]), "delivered" => delivered?}

  @doc "The result row a request_review names, or nil."
  @spec find_result([term], map) :: map | nil
  def find_result(rows, c),
    do: Enum.find(rows, &(is_map(&1) and &1["id"] == ((c["args"] || %{})["result"] || c["result"])))

  @doc "Context the reviewer planner gets: the producer's model, name, mode and thinking."
  @spec context(map, map, map, [term], [term]) :: map
  def context(a, res, prod, cands, series) do
    %{
      producer_model: prod["model"],
      producer_name: prod["name"] || res["node"],
      producer_mode:
        if(prod["mode"] || prod["settings"],
          do: Polianka.Settings.summary(Polianka.Settings.of_row(prod)),
          else: prod["role"]
        ),
      thinking: prod["thinking"],
      model: a["model"],
      cands: cands,
      focus: a["focus"],
      series: series
    }
  end

  @doc "Request id: the command's own id, else the reviewer session id."
  @spec request_id(map, String.t()) :: String.t()
  def request_id(c, rsid), do: c["id"] || c["cmd_id"] || rsid

  @doc "The review_requests list after adding this request."
  @spec requests(map, map, String.t(), String.t(), String.t()) :: [map]
  def requests(res, plan_request, req_id, rsid, at),
    do: (res["review_requests"] || []) ++ [Map.merge(plan_request, %{"id" => req_id, "reviewer" => rsid, "at" => at})]

  @doc "Spawn command for the reviewer session."
  @spec spawn_cmd(String.t(), String.t(), map, map | nil, String.t()) :: map
  def spawn_cmd(rsid, topic, spawn, root, model),
    do: %{
      "session" => rsid,
      "topic" => topic,
      "role" => "reviewer",
      "name" => spawn["name"],
      "parent" => root && root["id"],
      "model" => model,
      "spawn" => spawn
    }

  @doc "Every op this family owns."
  @spec ops() :: [String.t()]
  def ops, do: ["request_review", "review_result"]

  @doc "Apply the command (its `op` is one of `ops/0`) to the runtime state: `{reply, state}`."
  @spec apply(map, map) :: {map, map}
  def apply(%{"op" => "review_result"} = c, st), do: do_review_result("review_result", c, st)
  def apply(%{"op" => "request_review"} = c, st), do: do_request_review("request_review", c, st)

  # G45/C28 (TS resultsrt.ts requestReview): Lili asks a fresh reviewer session (another vendor's model
  # when possible) to check a result card; its report.json is handled when its turn ends (review_settled)
  # credo:disable-for-next-line
  defp do_request_review("request_review", c, st) do
    a = c["args"] || %{}
    topic = c["topic"] || a["topic"] || get_in(row(st, sid(c)), ["topic"])
    rows = Roots.results_of(st, topic)
    res = Review.find_result(rows, c)
    root = Roots.topic_root(st, topic)

    cond do
      not is_binary(topic) ->
        {err("request_review: topic required"), st}

      res == nil ->
        {err("unknown_result"), st}

      true ->
        prod = row(st, res["node"]) || root || %{}
        ctx = Review.context(a, res, prod, st.o[:review_models] || [], Roots.series_of(rows, res))

        case Polianka.Review.Reviewer.request(res, ctx) do
          {:error, e} -> {err(e), st}
          {:ok, plan} -> spawn_reviewer(st, c, topic, root, res, plan)
        end
    end
  end

  defp spawn_reviewer(st, c, topic, root, res, plan) do
    rsid = "rv_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    sp = plan.spawn
    {rep, st} = Lifecycle.apply(Map.put(Review.spawn_cmd(rsid, topic, sp, root, plan.model), "op", "spawn"), st)

    if rep["accepted"] do
      req_id = Review.request_id(c, rsid)

      st =
        Runtime.update(st, rsid, %{
          "review" => %{"result" => res["id"], "req" => req_id, "attempts" => 0, "node" => res["node"]}
        })

      reqs = Review.requests(res, plan.request, req_id, rsid, RootText.iso(now()))

      Effects.publish(st, %{"id" => res["node"], "topic" => topic}, "result.updated", %{
        "result" => res["id"],
        "patch" => %{"review_requests" => reqs},
        "takeaway" => "review requested for #{res["id"]} (#{plan.model})"
      })

      {ok(%{"session" => rsid, "model" => plan.model, "same_vendor" => plan.same_vendor}), st}
    else
      {rep, st}
    end
  end

  # G43: a reviewed result (Topic.Server result review) delivers the review text to the owner if live
  defp do_review_result("review_result", c, st) do
    sent =
      case Review.delivery(c) do
        {owner, text} ->
          Roots.live?(st, owner) and
            (
              Effects.send_message(st, owner, text)
              true
            )

        nil ->
          false
      end

    {ok(Review.result_reply(c, sent)), st}
  end
end
