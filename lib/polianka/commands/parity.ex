defmodule Polianka.Commands.Parity do
  @moduledoc """
  Shadow-phase check of the command log: the `commands` projection against the `hub_command` rows the topic
  server keeps. `report/2` takes the topic's projection state and its commands map and lists the differences.
  `log/2` appends them to var/parity/commands.jsonl.
  """
  alias Polianka.Commands.Stuck
  alias Polianka.Projection

  @final %{"ok" => "done", "error" => "failed", "failed" => "failed", "expired" => "expired"}

  @spec report(map(), map()) :: %{checked: non_neg_integer(), diffs: [map()]}
  def report(proj, commands) do
    rows = Map.new(Projection.rows(proj, "commands"), &{&1["id"], &1})

    diffs =
      for {id, c} <- commands, diff = diff(id, c, rows[id]), do: diff

    %{checked: map_size(commands), diffs: diffs}
  end

  @bubble %{"ok" => ~w(delivered read), "error" => ~w(failed), "failed" => ~w(failed), "expired" => ~w(expired)}

  @doc "Shadow check of the bubble state: `message_status` rows against the hub command statuses."
  @spec report(:bubble, map(), map()) :: %{checked: non_neg_integer(), diffs: [map()]}
  def report(:bubble, proj, commands) do
    rows = Map.new(Projection.rows(proj, "message_status"), &{&1["cmd_id"], &1})
    diffs = for {id, c} <- commands, diff = bubble_diff(id, c, rows[id]), do: diff
    %{checked: map_size(commands), diffs: diffs}
  end

  defp bubble_diff(id, _c, nil), do: %{"id" => id, "why" => "bubble missing"}

  defp bubble_diff(id, c, row) do
    ok = @bubble[c["status"]]
    if ok in [nil, []] or row["state"] in ok, do: nil, else: %{"id" => id, "why" => "bubble", "hub" => c["status"], "projection" => row["state"]}
  end

  defp diff(id, _c, nil), do: %{"id" => id, "why" => "missing in projection"}

  defp diff(id, c, row) do
    want = @final[c["status"]]
    if want in [nil, row["state"]], do: nil, else: %{"id" => id, "why" => "state", "hub" => want, "projection" => row["state"]}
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
    open = Map.filter(st.commands, fn {_, c} -> c["status"] in ["ok", "error", "failed", "expired"] end)
    r = report(st.proj, open)
    if r.diffs != [], do: log(st.topic, r)
    b = report(:bubble, st.proj, open)
    if b.diffs != [], do: log(st.topic, b)
    Stuck.note(st.topic, Stuck.summarize(st.proj))
    if map_size(st.commands) > map_size(open), do: arm()
    :ok
  end

  @spec log(String.t(), %{diffs: list()}) :: :ok
  def log(topic, %{diffs: diffs}) do
    path = Path.join(Polianka.Config.get(:parity_dir), "commands.jsonl")
    File.mkdir_p!(Path.dirname(path))
    lines = for d <- diffs, do: Jason.encode!(Map.put(d, "topic", topic)) <> "\n"
    Polianka.Persist.append!(path, lines)
  end
end
