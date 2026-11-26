defmodule Polianka.Commands.Parity do
  @moduledoc """
  Shadow-phase check of the command log: the `commands` projection against the `hub_command` rows the topic
  server keeps. `report/2` takes the topic's projection state and its commands map and lists the differences.
  `log/2` appends them to var/parity/commands.jsonl.
  """
  alias Polianka.Commands.Stuck
  alias Polianka.Persist.Raw
  alias Polianka.Projection

  @final %{"ok" => "done", "error" => "failed", "failed" => "failed", "dead" => "dead", "expired" => "expired"}

  @spec report(map(), map()) :: %{checked: non_neg_integer(), diffs: [map()]}
  def report(proj, commands) do
    rows = Map.new(Projection.rows(proj, "commands"), &{&1["id"], &1})

    diffs =
      for {id, c} <- commands, diff = diff(id, c, rows[id]), do: diff

    %{checked: map_size(commands), diffs: diffs}
  end

  @doc """
  The bubble state the session page derived from a hub command before `message_status` (the rules of the old
  `cmd_state/2`): what the projected row is compared with. A queued mark older than ten minutes reads delivered.
  """
  @spec legacy_state(map(), integer()) :: atom()
  def legacy_state(c, now_ms \\ System.os_time(:millisecond)) do
    stale = stale?(c, now_ms)

    case {c["status"], get_in(c, ["delivered", "how"])} do
      {s, _} when s in ["failed", "error", "dead", "expired", "rejected"] ->
        :failed

      {_, "failed"} ->
        :failed

      {_, how} when how in ["restarting", "starting", "queued"] ->
        if(stale, do: :delivered, else: String.to_existing_atom(how))

      {_, how} when is_binary(how) ->
        :delivered

      {"ok", _} ->
        if(stale, do: :delivered, else: :queued)

      _ ->
        if(c["queued"] == true, do: if(stale, do: :delivered, else: :queued), else: :sending)
    end
  end

  defp stale?(c, now_ms) do
    case DateTime.from_iso8601(to_string(c["sent_at"] || c["created_at"] || c["ts"] || "")) do
      {:ok, d, _} -> now_ms - DateTime.to_unix(d, :millisecond) > Polianka.Config.get(:parity_stale_ms)
      _ -> false
    end
  end

  @doc "Shadow check of the bubble: `Bubble.status/1` of the `message_status` row against the old derivation from the hub command."
  @spec report(:bubble, map(), map()) :: %{checked: non_neg_integer(), diffs: [map()]}
  def report(:bubble, proj, commands, now_ms \\ System.os_time(:millisecond)) do
    rows = Map.new(Projection.rows(proj, "message_status"), &{&1["cmd_id"], &1})
    now = DateTime.from_unix!(now_ms, :millisecond)
    diffs = for {id, c} <- commands, diff = bubble_diff(id, c, rows[id], now_ms, now), do: diff
    %{checked: map_size(commands), diffs: diffs}
  end

  defp bubble_diff(id, c, row, now_ms, now) do
    old = legacy_state(c, now_ms)
    new = Polianka.Bubble.status(row, now)
    # read is delivered seen by the session, and the old page folded expired into failed
    if old == new or {old, new} in [{:delivered, :read}, {:failed, :expired}] or (row == nil and old == :sending),
      do: nil,
      else: %{
        "id" => id,
        "why" => "bubble",
        "hub" => old,
        "projection" => new,
        "status" => c["status"],
        "how" => get_in(c, ["delivered", "how"])
      }
  end

  defp diff(id, _c, nil), do: %{"id" => id, "why" => "missing in projection"}

  defp diff(id, c, row) do
    want = @final[c["status"]]

    if want in [nil, row["state"]],
      do: nil,
      else: %{"id" => id, "why" => "state", "hub" => want, "projection" => row["state"]}
  end

  @doc "Arm one `:parity_tick` for the calling topic server (once until it fires)."
  def arm do
    unless Process.get(:parity_armed) do
      Process.put(:parity_armed, true)
      Process.send_after(self(), :parity_tick, Polianka.Config.get(:parity_ms))
    end

    :ok
  end

  @doc "The tick: compare final commands with the projection, log differences, record stuck counts, re-arm while commands are open."
  def tick(st) do
    Process.delete(:parity_armed)
    do_tick(st)
  rescue
    e -> tick_failed(st, Exception.format(:error, e, __STACKTRACE__))
  catch
    kind, reason -> tick_failed(st, Exception.format(kind, reason, __STACKTRACE__))
  end

  # the parity tick is a diagnostic: whatever it hits (a bad log path, an unencodable diff, a missing module) is logged
  # and dropped, never allowed to take the topic server down with it
  defp tick_failed(st, text) do
    require Logger
    Logger.error("parity tick failed for #{inspect(st.topic)}: #{text}")
    Polianka.Counters.crash("parity_tick", String.slice(text, 0, 200))
    :ok
  end

  defp do_tick(st) do
    open = Map.filter(st.commands, fn {_, c} -> c["status"] in ["ok", "error", "failed", "dead", "expired"] end)
    r = report(st.proj, open)
    if r.diffs != [], do: log(st.topic, r)
    b = report(:bubble, st.proj, st.commands)
    if b.diffs != [], do: log(st.topic, b)
    Stuck.note(st.topic, Stuck.summarize(st.proj))
    Polianka.Topic.TablesParity.sample(st.topic)
    if map_size(st.commands) > map_size(open), do: arm()
    :ok
  end

  @spec log(String.t(), %{diffs: list()}) :: :ok
  def log(topic, %{diffs: diffs}) do
    path = Path.join(Polianka.Config.get(:parity_dir), "commands.jsonl")
    File.mkdir_p!(Path.dirname(path))
    lines = for d <- diffs, do: JSON.encode!(Map.put(d, "topic", topic)) <> "\n"
    Raw.append!(:log, path, lines)
  end
end
