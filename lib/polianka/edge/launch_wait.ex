defmodule Polianka.Edge.LaunchWait do
  @moduledoc """
  Runs in a session's delivery queue for a message sent while the session is still starting: waits for the
  launch to end, then sends it to the live session. A failed launch fails the message at once (H8: it shows
  not sent, with Resend).
  """

  @doc "`row` reads the session row (nil if gone), `send_live` delivers to a live row."
  def run(row, send_live, tries \\ 2400) do
    case read(row) do
      %{"status" => "starting"} when tries > 0 ->
        Process.sleep(50)
        run(row, send_live, tries - 1)

      %{"status" => "failed"} = s ->
        {:error, {:launch_failed, s["error"]}}

      %{} = s ->
        send_live.(s)

      nil ->
        {:error, {:launch_failed, "session gone"}}
    end
  end

  defp read(row) do
    row.()
  catch
    :exit, _ -> nil
  end
end
