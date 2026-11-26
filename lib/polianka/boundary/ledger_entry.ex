defmodule Polianka.Boundary.LedgerEntry do
  @moduledoc """
  Boundary parser for the `entry` of a `ledger.appended` event. `id` is required (an entry without
  one is skipped by the projection), `by`, `source` and `fields` must be maps when present (a blank
  value reads as `%{}`), and `status` is `"proposed"` or else `"active"`. Every other key keeps the
  raw value the writer sent: the projection decides its defaults, so a stored row stays the same.
  Unknown keys are dropped, a struct is never stored (the projection rows stay string-keyed maps).
  """
  alias Polianka.Boundary.Parse

  @enforce_keys [:id]
  defstruct [
    :id,
    :topic,
    :type,
    :text,
    :body,
    :ts,
    :human_owned,
    :pinned,
    :tags,
    :links,
    :thread,
    :scope,
    :supersedes,
    :capture,
    :why,
    :qid,
    :supersede_reason,
    by: %{},
    source: %{},
    fields: %{},
    status: "active"
  ]

  @type t :: %__MODULE__{}

  @raw ~w(topic type text body ts human_owned pinned tags links thread scope supersedes capture why qid supersede_reason)

  @spec parse(term()) :: {:ok, t()} | :skip | {:error, term()}
  def parse(raw) do
    if blank_id?(raw), do: :skip, else: Parse.check(:ledger_entry, raw, &entry/1)
  end

  # an entry without an id is no entry (the event carried none): skipped, not counted as a parse error
  defp blank_id?(v) when v in [nil, "", false, 0], do: true
  defp blank_id?(%{} = m) when not is_struct(m), do: m["id"] in [nil, "", false, 0]
  defp blank_id?(_), do: false

  defp entry(%{} = m) when not is_struct(m) do
    m = Parse.stringify(m)

    with {:ok, by} <- map(m, "by"),
         {:ok, source} <- map(m, "source"),
         {:ok, fields} <- map(m, "fields") do
      raw = Map.new(@raw, fn k -> {String.to_existing_atom(k), m[k]} end)

      {:ok,
       struct!(
         __MODULE__,
         Map.merge(raw, %{id: m["id"], by: by, source: source, fields: fields, status: status(m["status"])})
       )}
    end
  end

  defp entry(_), do: {:error, :not_a_map}

  defp map(m, k) do
    case m[k] do
      v when v in [nil, "", false, 0] -> {:ok, %{}}
      %{} = v when not is_struct(v) -> {:ok, Parse.stringify(v)}
      _ -> {:error, {:not_a_map, k}}
    end
  end

  defp status(s) when s in ["active", "proposed"], do: s
  defp status(_), do: "active"
end
