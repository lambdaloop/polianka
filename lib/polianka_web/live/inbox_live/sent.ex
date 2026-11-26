defmodule PoliankaWeb.InboxLive.Sent do
  @moduledoc """
  The follow-ups the inbox page sent (Continue on a stopped turn), each shown with its real message state: the
  projected `message_status` row of its command (`Polianka.Bubble`), the same state a session page bubble shows.
  A failed or expired one offers Resend, which sends the same command again under the same id.
  """
  use Phoenix.Component
  alias Polianka.Bubble
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.HomeLive.Pages

  @status_events ~w(input.delivered turn.started input.received command.created command.result command.expired)

  @doc "Remember the command `cid` sent to session `nid` of topic `tid`."
  def add(socket, cid, nid, tid) when is_binary(cid) and is_binary(nid) do
    sent = socket.assigns[:sent] || []

    if Enum.any?(sent, &(&1.cid == cid)),
      do: socket,
      else: refresh(assign(socket, sent: sent ++ [%{cid: cid, nid: nid, tid: tid, row: nil}]))
  end

  def add(socket, _cid, _nid, _tid), do: socket

  @doc "Reread the message state of every sent follow-up."
  def refresh(socket) do
    sent = socket.assigns[:sent] || []
    rows = for nid <- sent |> Enum.map(& &1.nid) |> Enum.uniq(), into: %{}, do: {nid, rows(nid, sent)}
    assign(socket, sent: Enum.map(sent, &%{&1 | row: get_in(rows, [&1.nid, &1.cid]) || &1.row}))
  end

  defp rows(nid, sent) do
    ids = for s <- sent, s.nid == nid, do: s.cid

    case Pages.read(:message_status, [nid, [ids: ids]]) do
      {:ok, rs} when is_list(rs) -> Map.new(rs, &{&1["cmd_id"], &1})
      _ -> %{}
    end
  end

  @doc "True when one of the events changes a message state."
  def status_event?(evs), do: Enum.any?(List.wrap(evs), &(Data.g(&1, :type) in @status_events))

  @doc "Send follow-up `cid` again (same command id)."
  def resend(socket, cid) do
    case Enum.find(socket.assigns[:sent] || [], &(&1.cid == cid)) do
      nil ->
        {socket, nil}

      s ->
        msg =
          case Pages.action(:retry_command, [cid, [topic: s.tid]]) do
            {:ok, _} -> "Sent again."
            {:error, {_, why}} when is_binary(why) -> "Failed: " <> why
            {:error, why} -> "Failed: " <> Pages.format_err(why)
          end

        {refresh(socket), msg}
    end
  end

  attr :sent, :list, default: []

  def list(assigns) do
    ~H"""
    <div :if={@sent != []} id="sent-list">
      <p :for={s <- @sent} class={"small pend-#{Bubble.status(s.row)}"} id={"sent-#{s.cid}"}>
        Resume sent · {Bubble.label(Bubble.status(s.row), :follow_up)}
        <button :if={Bubble.resend?(Bubble.status(s.row))} class="btn" phx-click="resend" phx-value-cid={s.cid}
          id={"resend-#{s.cid}"}>Resend</button>
      </p>
    </div>
    """
  end
end
