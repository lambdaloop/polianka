defmodule Polianka.Bubble do
  @moduledoc """
  The one reader of a message's state: maps a `message_status` row to the bubble atom, the label and
  whether Resend shows. Any `sending` older than 24 h reads as expired (old messages never hang).
  """
  @stale_s 86_400

  @doc "Bubble state atom for a `message_status` row (nil row = still sending)."
  def status(row, now \\ DateTime.utc_now())
  def status(nil, _now), do: :sending

  def status(%{"state" => "sending"} = row, now), do: if(stale?(row, now), do: :expired, else: :sending)
  def status(%{"state" => "queued", "reason" => "restarting"}, _), do: :restarting
  def status(%{"state" => "queued", "reason" => "starting"}, _), do: :starting
  def status(%{"state" => "queued"}, _), do: :queued
  def status(%{"state" => s}, _) when s in ["delivered", "read", "failed", "expired"], do: String.to_existing_atom(s)
  def status(_, _), do: :sending

  @doc "Label of a bubble state (the single label table); a follow-up waits for the turn to end, not for a tool call."
  def label(state, mode \\ nil)
  def label(:queued, :follow_up), do: "queued · waits for the turn to end"
  def label(:sending, _), do: "sending…"
  def label(:queued, _), do: "queued · waiting for the agent's tool call to finish"
  def label(:restarting, _), do: "queued · session restarting"
  def label(:starting, _), do: "queued · starting up"
  def label(:delivered, _), do: "delivered"
  def label(:read, _), do: "read"
  def label(:failed, _), do: "not sent"
  def label(:expired, _), do: "expired"

  @doc "Resend shows only for failed and expired messages."
  def resend?(state), do: state in [:failed, :expired]

  defp stale?(%{"since" => since}, now) when is_binary(since) do
    case DateTime.from_iso8601(since) do
      {:ok, dt, _} -> DateTime.diff(now, dt) > @stale_s
      _ -> false
    end
  end

  defp stale?(_, _), do: false
end
