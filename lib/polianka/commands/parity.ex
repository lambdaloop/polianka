defmodule Polianka.Commands.Parity do
  @moduledoc """
  Shadow-phase check of the command log: the `commands` projection against the `hub_command` rows the topic
  server keeps. `report/2` takes the topic's projection state and its commands map and lists the differences.
  `log/2` appends them to var/parity/commands.jsonl.
  """
  alias Polianka.Projection

  @final %{"ok" => "done", "error" => "failed", "failed" => "failed", "expired" => "expired"}

  @spec report(map(), map()) :: %{checked: non_neg_integer(), diffs: [map()]}
  def report(proj, commands) do
    rows = Map.new(Projection.rows(proj, "commands"), &{&1["id"], &1})

    diffs =
      for {id, c} <- commands, diff = diff(id, c, rows[id]), do: diff

    %{checked: map_size(commands), diffs: diffs}
  end

  defp diff(id, _c, nil), do: %{"id" => id, "why" => "missing in projection"}

  defp diff(id, c, row) do
    want = @final[c["status"]]
    if want in [nil, row["state"]], do: nil, else: %{"id" => id, "why" => "state", "hub" => want, "projection" => row["state"]}
  end

  @spec log(String.t(), %{diffs: list()}) :: :ok
  def log(topic, %{diffs: diffs}) do
    path = Path.join(Application.get_env(:polianka, :parity_dir, "var/parity"), "commands.jsonl")
    File.mkdir_p!(Path.dirname(path))
    lines = for d <- diffs, do: Jason.encode!(Map.put(d, "topic", topic)) <> "\n"
    File.write!(path, lines, [:append])
  end
end
