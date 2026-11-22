defmodule Polianka.Pi.Switch do
  @moduledoc """
  G59/G60: the harness switch of a topic root between pi and jcode (TS `ext/host/jcode-root.ts` 63-89, 171-189), on a
  root's jcode home (`<home>/topic.json` = the identity file, `Polianka.Pi.Sync`).

    * `prepare_jcode_root/3`, before the jcode root (manager) starts on `home`:
      - no `topic.json` and a pi topic of that name in `cwd` (`Pi.Import.find_topic/2`): adopt it. pi's conversation
        seeds a new jcode session, pi's cost goes to `polianka-cost.json`, `topic.json` gets pi's entry (same topic id,
        root session id), the new `sid`, `imported_from`, `sync` and pi's model as `pending_model` (G60). Refused while
        a live pi root holds the topic's root.lock.
      - `topic.json` with a `sid`: `Sync.import_pi_delta/1` copies what pi added since the last switch (G59).
    * `finish_jcode_root/3`, after the jcode root stopped (daemon gone, session record final):
      `Sync.export_jcode_to_pi/1` so a pi root resumes the topic with jcode's turns, model and cost.
    * `take_pending_model/1`: drop `pending_model` once the manager took it up.

  Failures of the copy itself are logged and never block the root (TS: "pi sync (import) failed").
  """
  require Logger
  alias Polianka.Adopt.{Lock, TsTopic}
  alias Polianka.Pi.{Import, Sync}

  @doc """
  Returns `{:ok, %{seeded: n | nil, imported: n}}` or `{:error, {:open_in_pi, lock}}`. `opts[:find]` overrides
  `Import.find_topic/2` (tests).
  """
  def prepare_jcode_root(home, cwd, name, opts \\ []) do
    identity = identity(home)

    if File.exists?(identity) do
      {:ok, %{seeded: nil, imported: import_delta(home, identity)}}
    else
      find = opts[:find] || (&Import.find_topic/2)

      case find.(cwd, name) do
        nil -> {:ok, %{seeded: nil, imported: 0}}
        pi -> seed(home, cwd, name, pi, identity)
      end
    end
  end

  defp seed(home, cwd, name, pi, identity) do
    lock = Lock.read(TsTopic.lock_path(cwd, pi.entry["topic_id"]))

    if lock && not Lock.stale?(lock) do
      {:error, {:open_in_pi, lock}}
    else
      sid = Import.new_session_id()
      n = Import.seed_session(home, sid, pi, cwd, name)
      cost = Sync.pi_total_cost(pi.file)
      if cost > 0, do: Import.write_atomic(Path.join(home, "polianka-cost.json"), JSON.encode!(%{"total" => cost, "byModel" => %{"pi/earlier" => cost}, "unpriced" => %{}}))
      sync = %{"pi_file" => pi.file, "pi_leaf" => Sync.pi_leaf(pi.file), "jcode_msgs" => n, "cost" => cost}

      ident =
        %{"entry" => pi.entry, "sid" => sid, "sync" => sync,
          "imported_from" => %{"harness" => "pi", "file" => pi.file, "at" => DateTime.utc_now() |> DateTime.to_iso8601()}}
        |> then(&case Sync.pi_model_pref(pi.file) do nil -> &1; pm -> Map.put(&1, "pending_model", pm) end)

      Import.write_atomic(identity, JSON.encode!(ident))
      Logger.info("pi switch: adopted pi topic #{pi.entry["topic_id"]} (#{name}): #{n} messages from #{pi.file}")
      {:ok, %{seeded: n, imported: 0}}
    end
  end

  defp import_delta(home, identity) do
    case Import.read_json(identity) do
      %{"sid" => sid} when is_binary(sid) ->
        try do
          Sync.import_pi_delta(%{home: home, sid: sid, identity: identity})
        rescue
          e -> Logger.warning("pi sync (import) failed: #{Exception.message(e)}"); 0
        end

      _ ->
        0
    end
  end

  @doc "jcode → pi after the root stopped. Returns the number of pi messages written (0 when nothing to do or on failure)."
  def finish_jcode_root(home, cwd, name) do
    identity = identity(home)

    case Import.read_json(identity) do
      %{"sid" => sid, "entry" => %{} = entry} when is_binary(sid) ->
        try do
          Sync.export_jcode_to_pi(%{cwd: cwd, name: name, entry: entry, home: home, sid: sid, identity: identity})
        rescue
          e -> Logger.warning("pi sync (export) failed: #{Exception.message(e)}"); 0
        end

      _ ->
        0
    end
  end

  @doc "Remove `pending_model` from `topic.json` (the manager applied it)."
  def take_pending_model(home) do
    identity = identity(home)

    case Import.read_json(identity) do
      %{"pending_model" => pm} = ident -> Import.write_atomic(identity, JSON.encode!(Map.delete(ident, "pending_model"))); pm
      _ -> nil
    end
  end

  def identity(home), do: Path.join(home, "topic.json")
end
