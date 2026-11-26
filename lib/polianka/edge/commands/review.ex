defmodule Polianka.Edge.Commands.Review do
  @moduledoc "Pure part of the `review_result` / `request_review` family (step 10)."

  @doc "The text to deliver to the owner of a reviewed result, or nil when the command carries none."
  @spec delivery(map) :: {String.t(), String.t()} | nil
  def delivery(c) do
    a = c["args"] || %{}
    if is_binary(a["deliver"]) and is_binary(a["owner"]), do: {a["owner"], a["deliver"]}
  end

  @doc "Reply of review_result."
  @spec result_reply(map, boolean) :: map
  def result_reply(c, delivered?), do: %{"result" => get_in(c, ["args", "result"]), "fact" => get_in(c, ["args", "fact"]), "delivered" => delivered?}

  @doc "The result row a request_review names, or nil."
  @spec find_result([term], map) :: map | nil
  def find_result(rows, c), do: Enum.find(rows, &(is_map(&1) and &1["id"] == ((c["args"] || %{})["result"] || c["result"])))

  @doc "Context the reviewer planner gets: the producer's model, name, mode and thinking."
  @spec context(map, map, map, [term], [term]) :: map
  def context(a, res, prod, cands, series) do
    %{producer_model: prod["model"], producer_name: prod["name"] || res["node"], producer_mode: prod["mode"] || prod["role"],
      thinking: prod["thinking"], model: a["model"], cands: cands, focus: a["focus"], series: series}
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
    do: %{"session" => rsid, "topic" => topic, "role" => "reviewer", "name" => spawn["name"], "parent" => root && root["id"], "model" => model, "spawn" => spawn}
end
