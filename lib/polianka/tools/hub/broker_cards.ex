defmodule Polianka.Tools.Hub.BrokerCards do
  @moduledoc """
  Manager checks for broker cards routed to the manager, answered once: a job inside Lili's topic
  access, and a publish, upload or data delete inside the code bounds (`Polianka.Broker.ManagerBounds`).
  Declining is always within bounds. Anything outside the bounds stays on Lili's list.
  """

  alias Polianka.ApprovalMode
  alias Polianka.Broker
  alias Polianka.Broker.{Glue, ManagerBounds}

  @doc "The broker classes the manager may answer: jobs and the code-bounded classes."
  def classes, do: ["jobs" | ManagerBounds.classes()]

  @doc "`{:ok, chk}` when the manager may answer `opt` on the broker card `ask` of class `cls`, else `{:error, why}`."
  def check(ask, cls, "once", ctx) do
    if ApprovalMode.manager_decides?(ApprovalMode.for_topic(ctx.topic), cls),
      do: check_once(ask, cls, ctx),
      else: {:error, "the topic's approval mode sends a #{cls} to Lili: the manager may not answer it"}
  end

  def check(_ask, "jobs", _opt, _ctx),
    do: {:error, "a job inside Lili's topic access runs once: the manager may answer once or deny"}

  def check(_ask, cls, _opt, _ctx),
    do: {:error, "a #{cls} inside the code bounds runs once: the manager may answer once or deny"}

  defp check_once(ask, "jobs", ctx) do
    if Broker.granted?(Glue.topic_access_grants(ctx.topic), request(ask, "jobs", ctx)),
      do: bounds(ask, "jobs", "inside Lili's topic access (runs once)"),
      else: {:error, "not inside Lili's topic access any more: the job goes to Lili"}
  end

  defp check_once(ask, cls, ctx) do
    case ManagerBounds.check(request(ask, cls, ctx)) do
      :ok -> bounds(ask, cls, "inside the code bounds (runs once)")
      {:error, why} -> {:error, why}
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
