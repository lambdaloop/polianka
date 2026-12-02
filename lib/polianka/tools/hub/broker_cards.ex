defmodule Polianka.Tools.Hub.BrokerCards do
  @moduledoc """
  Manager checks for broker cards routed to the manager, answered once: a job, publish, upload or data
  delete. The only bound is the hard floor (`Polianka.Broker.Floor`), already refused when the request was
  made; it is checked again here in case the floor changed while the card waited. Declining is always allowed.
  """

  alias Polianka.ApprovalMode
  alias Polianka.Broker.Floor

  @doc "The broker classes the manager may answer: jobs, publish, upload and data_delete."
  def classes, do: ["jobs", "publish", "upload", "data_delete"]

  @doc "`{:ok, chk}` when the manager may answer `opt` on the broker card `ask` of class `cls`, else `{:error, why}`."
  def check(ask, cls, "once", ctx) do
    if ApprovalMode.manager_decides?(ApprovalMode.for_topic(ctx.topic), cls),
      do: check_once(ask, cls, ctx),
      else: {:error, "the topic's approval mode sends a #{cls} to Lili: the manager may not answer it"}
  end

  def check(_ask, cls, _opt, _ctx),
    do: {:error, "a #{cls} request runs once: the manager may answer once or deny"}

  defp check_once(ask, cls, ctx) do
    case Floor.check(request(ask, cls, ctx)) do
      :ok -> bounds(ask, cls, "above the hard floor (runs once)")
      {:floor, reason} -> {:error, "refused: " <> reason}
    end
  end

  defp request(ask, cls, ctx) do
    %{
      "class" => cls,
      "argv" => ask["argv"] || [],
      "cwd" => ask["cwd"],
      "paths" => ask["paths"] || [],
      "topic" => ctx.topic
    }
  end

  defp bounds(ask, cls, text) do
    {:ok, %{kind: cls, bounds: text, class: cls, session: ask["session"] || ask["node"]}}
  end
end
