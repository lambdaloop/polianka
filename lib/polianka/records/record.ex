defmodule Polianka.Records.Record do
  @moduledoc """
  One stored record (records-and-reconcilers design, spec c10).

  A record is keyed by `{kind, id, half}`:

    * `"wanted"`: written only by a decider of the kind; `version` goes up by one on every change.
    * `"seen"`: written only by the record's owner; `seen_version` names the wanted version it describes, and it
      always carries a `reason` and a time (`updated_ms`).
    * `"request"`: once-only work. The sender creates it (state `"new"`) before anything runs; the owner (the
      receiver) moves it `new -> accepted -> running -> done | failed`; either side may cancel a request that is not
      final. A final state is never left, and writing the same final state again is a no-op.

  `seq` is the store-wide sequence number, reassigned on every write: a reader pulls "everything after cursor N".
  `state` of a wanted record is `"active"` or `"ending"` (rule 8: ending is a state). `parent` (`"kind:id"`) ties a
  request to the wanted record whose ending cancels it.
  """

  @halves ~w(wanted seen request)
  @req_states ~w(new accepted running done failed cancelled)
  @final ~w(done failed cancelled)
  @schema_v 1

  @derive {JSON.Encoder, except: []}
  defstruct kind: nil,
            id: nil,
            half: nil,
            topic: nil,
            owner: nil,
            writer: nil,
            version: 0,
            seen_version: nil,
            state: nil,
            parent: nil,
            data: %{},
            reason: nil,
            deadline_ms: nil,
            schema_v: @schema_v,
            updated_ms: 0,
            seq: 0

  @type half :: String.t()
  @type t :: %__MODULE__{
          kind: String.t(),
          id: String.t(),
          half: half(),
          topic: String.t() | nil,
          owner: String.t() | nil,
          writer: String.t() | nil,
          version: non_neg_integer(),
          seen_version: non_neg_integer() | nil,
          state: String.t() | nil,
          parent: String.t() | nil,
          data: map(),
          reason: String.t() | nil,
          deadline_ms: integer() | nil,
          schema_v: pos_integer(),
          updated_ms: integer(),
          seq: non_neg_integer()
        }

  def halves, do: @halves
  def request_states, do: @req_states
  def final_states, do: @final
  def schema_v, do: @schema_v
  def final?(%__MODULE__{half: "request", state: s}), do: s in @final
  def final?(_), do: false
  def ending?(%__MODULE__{half: "wanted", state: "ending"}), do: true
  def ending?(_), do: false

  @doc "The `\"kind:id\"` reference other records use as `parent`."
  def ref(%__MODULE__{kind: k, id: id}), do: k <> ":" <> id

  @doc ~S(Role part of a writer identity: `"session:s_1"` -> `"session"`, `"lili"` -> `"lili"`.)
  def role(nil), do: nil
  def role(writer) when is_binary(writer), do: writer |> String.split(":", parts: 2) |> hd()

  @cols ~w(seq kind id half topic owner writer version seen_version state parent data reason deadline_ms schema_v updated_ms)
  @col_keys Enum.map(@cols, &{&1, String.to_atom(&1)})
  def cols, do: @cols

  def to_row(%__MODULE__{} = r) do
    [
      r.seq,
      r.kind,
      r.id,
      r.half,
      r.topic,
      r.owner,
      r.writer,
      r.version,
      r.seen_version,
      r.state,
      r.parent,
      JSON.encode!(r.data || %{}),
      r.reason,
      r.deadline_ms,
      r.schema_v,
      r.updated_ms
    ]
  end

  def from_row([seq, kind, id, half, topic, owner, writer, v, sv, state, parent, data, reason, dl, schema_v, upd]) do
    %__MODULE__{
      seq: seq,
      kind: kind,
      id: id,
      half: half,
      topic: topic,
      owner: owner,
      writer: writer,
      version: v,
      seen_version: sv,
      state: state,
      parent: parent,
      data: decode(data),
      reason: reason,
      deadline_ms: dl,
      schema_v: schema_v,
      updated_ms: upd
    }
  end

  @doc "Plain map for JSON fixtures and the wire (string keys)."
  def to_map(%__MODULE__{} = r), do: r |> Map.from_struct() |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

  @doc "Parse a map with string or atom keys; unknown keys are ignored. Returns `{:ok, t}` or `{:error, reason}`."
  def from_map(m) when is_map(m) do
    pairs = for {k, a} <- @col_keys, v = Map.get(m, k, Map.get(m, a)), v != nil, do: {a, v}
    validate(struct(__MODULE__, pairs))
  end

  @doc "Shape checks that hold for every record regardless of history."
  def validate(%__MODULE__{} = r) do
    case shape_error(r) || half_error(r) do
      nil -> {:ok, r}
      e -> {:error, e}
    end
  end

  defp shape_error(r) do
    cond do
      not is_binary(r.kind) or r.kind == "" -> :bad_kind
      not is_binary(r.id) or r.id == "" -> :bad_id
      r.half not in @halves -> :bad_half
      not is_integer(r.version) or r.version < 0 -> :bad_version
      not is_map(r.data) -> :bad_data
      r.schema_v > @schema_v -> :newer_schema
      true -> nil
    end
  end

  defp half_error(%{half: "request", state: s}) when s not in @req_states, do: :bad_state
  defp half_error(%{half: "wanted", state: s}) when s not in ["active", "ending"], do: :bad_state
  defp half_error(%{half: "seen", seen_version: sv}) when not is_integer(sv), do: :seen_without_version
  defp half_error(%{half: "seen", reason: r}) when not is_binary(r), do: :seen_without_reason
  defp half_error(_), do: nil

  defp decode(nil), do: %{}
  defp decode(s) when is_binary(s), do: JSON.decode!(s)
end
