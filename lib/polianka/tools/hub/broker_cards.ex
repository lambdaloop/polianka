defmodule Polianka.Tools.Hub.BrokerCards do
  @moduledoc """
  Manager checks for broker cards routed to the manager, answered once: a job, publish, upload or data
  delete. Nothing bounds these cards: the manager may allow the run once (`once`), allow it once with the
  sandbox masks lifted (`once_lift`), or decline. Each run is recorded in the audit, and a database under the
  hub data dir is copied before it is written (`Polianka.Broker.Safeguard`).
  """

  @doc "The broker classes the manager may answer: jobs, publish, upload and data_delete."
  def classes, do: ["jobs", "publish", "upload", "data_delete"]

  @doc "`{:ok, chk}` when the manager may answer `opt` on the broker card `ask` of class `cls`, else `{:error, why}`."
  def check(ask, cls, "once", _ctx), do: {:ok, bounds(ask, cls, "runs once")}
  def check(ask, cls, "once_lift", _ctx), do: {:ok, bounds(ask, cls, "runs once, masks lifted")}

  def check(_ask, cls, _opt, _ctx),
    do: {:error, "a #{cls} request runs once: the manager may answer once, once with masks lifted, or deny"}

  defp bounds(ask, cls, text) do
    %{kind: cls, bounds: text, class: cls, session: ask["session"] || ask["node"]}
  end
end
