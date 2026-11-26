defmodule Polianka.Watches.WakeRows do
  @moduledoc """
  The open wake commands of a watch hub (step 09c), one `Polianka.Persist` row (`:watch_wake`) per command, written
  before the command is submitted to `Polianka.Commands.Queue` and deleted when its final answer arrives. A restarted
  hub (or node) reads them back and submits them again: the command id is the idempotence key, so a command the queue
  still knows is not sent twice. Armed watches, guards and checkpoints are not here: they are the projection's
  `watch.registered` / `checkpoint` events and the hub's pid-bound snapshot.
  """
  alias Polianka.Persist

  @doc "Directory of the rows of the hub with `cfg`."
  def dir(cfg),
    do:
      Map.get(cfg, :dir) ||
        Path.join(Polianka.Config.get(:data_dir) || System.tmp_dir!(), "watches/" <> to_string(cfg.topic))

  defp key(cfg, id), do: Path.join(dir(cfg), "wake." <> String.replace(id, ~r/[^A-Za-z0-9_-]/, "-") <> ".json")

  @doc "Write the row of an open command (`items` need `id`, `kind`, `wid`, `at`)."
  def save(cfg, cmd, owner, items) do
    row = %{
      "cmd" => cmd,
      "owner" => owner,
      "items" => Enum.map(items, &%{"id" => &1.id, "kind" => &1.kind, "wid" => &1[:wid], "at" => &1[:at]})
    }

    Persist.put(:watch_wake, key(cfg, cmd["id"]), row)
  end

  def drop(cfg, id), do: Persist.delete(:watch_wake, key(cfg, id))

  @doc "`[{cmd, owner, items}]` of the open commands."
  def load(cfg) do
    for k <- Persist.list(:watch_wake, dir(cfg)),
        %{"cmd" => %{} = cmd, "owner" => owner, "items" => items} <- [Persist.get(:watch_wake, k)] do
      {cmd, owner, Enum.map(items, &%{id: &1["id"], kind: &1["kind"], wid: &1["wid"], at: &1["at"]})}
    end
  end
end
