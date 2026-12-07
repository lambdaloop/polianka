defmodule Polianka.Records.Presence do
  @moduledoc """
  Kind `presence` (lane D1): Lili's forced presence for a topic (present/away, optional `until`) is a wanted record
  whose home is the hub, id = topic, deciders lili and hub, owner hub. `presence_ping` stays a hint (not stored).

  The hub's reconciler applies the wanted state the way the old `presence` command did (root prompt view plus a
  `presence.changed` event, `Polianka.Edge.Commands.Docs`) and writes the seen half with the applied version, so a
  restarted hub re-applies whatever is wanted (no lost presence) and the page reads what was applied.

  Data (shared-edits "D1 message and presence data keys"): `"forced"` (`"present"`, `"away"` or `"auto"`),
  `"until_ms"` (ms or nil), `"via"`.
  Mode: `Polianka.Records.Switch` kind `presence`, topic = the record's topic; `old` does nothing.

  State (Runner `:state`): `%{store: store}` plus optional `:apply` (`fn cmd -> {:ok, reply} | {:error, why}`); the
  default is `Polianka.Edge.Runtime.handle/1`.

  Callers: `want/6` has exactly one production caller, and needs no other. Every way to force presence (the topic
  settings page `:set_presence`, the hub CLI `presence`, a jcode or Lili command) goes through the `presence`
  command (`Polianka.Edge.Commands.Docs`), which in mode `new` writes the wanted half here (writer `lili` for a
  human or Lili, else `hub`) instead of applying it. The reconciler (hub runner, `Polianka.Records.Runners`) is the
  only reader; the wake path reads the applied root prompt view, never this record. `presence_ping` is not a
  record (spec sort.md row 43), so nothing else should call `want/6`.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Record, Store, Switch}

  @kind "presence"
  @states ~w(present away auto)

  def kind, do: @kind

  @doc "Want `state` (`present`/`away`/`auto`) for `topic` as `writer` (lili or hub)."
  @spec want(Store.store(), String.t(), String.t(), String.t(), integer() | nil, String.t() | nil) ::
          {:ok, Record.t() | :unchanged} | {:error, term()}
  def want(store, writer, topic, state, until \\ nil, via \\ nil) when state in @states do
    data = %{"forced" => state, "until_ms" => until, "via" => via}
    Store.want(store, writer, @kind, topic, topic: topic, owner: "hub", data: data, reason: "presence #{state}")
  end

  @doc """
  The command the old path ran for a wanted record. `"from_record"` tells the `presence` op to apply it (in mode new
  a plain `presence` command only stores this record, `Polianka.Edge.Commands.Docs`).
  """
  def command_of(%Record{id: topic, data: d}) do
    %{
      "op" => "presence",
      "from_record" => true,
      "topic" => topic,
      "via" => d["via"] || "records",
      "args" => %{"topic" => topic, "state" => d["forced"], "until" => d["until_ms"]}
    }
  end

  @impl true
  def fetch(_key, _st), do: {:ok, nil}

  @impl true
  def reconcile(%{wanted: %Record{} = w}, _actual, st) do
    cond do
      Switch.old?(store!(st), @kind, w.topic || w.id) -> {:pending, "mode old: the presence command applies it", %{}}
      Record.ending?(w) -> {:seen, "gone", "presence cleared", %{}}
      true -> apply_wanted(w, st)
    end
  end

  defp apply_wanted(w, st) do
    case (Map.get(st, :apply) || (&live_apply/1)).(command_of(w)) do
      {:ok, _} -> {:ok, "applied #{w.data["forced"]} v#{w.version}"}
      {:error, why} -> {:error, "not applied: #{inspect(why, limit: 5)}"}
    end
  end

  defp live_apply(cmd) do
    case Polianka.Edge.Runtime.handle(cmd) do
      %{"accepted" => false} = r -> {:error, r["error"] || "refused"}
      r -> {:ok, r}
    end
  catch
    kind, why -> {:error, "#{kind}: #{inspect(why, limit: 5)}"}
  end

  defp store!(%{store: s}), do: s
  defp store!(st), do: raise(ArgumentError, "#{inspect(__MODULE__)} needs state %{store: ...}, got #{inspect(st)}")
end
