defmodule Polianka.Records.Switch do
  @moduledoc """
  Record identities and link capabilities of the records path (spec c13, c14 contract 0.7).

  Every kind runs on records; the per-topic migration switch and its old and shadow modes are retired. What stays:

    * `owner/1`, the owner identity of a topic's records (`node:<topic>`);
    * the `"switch"` kind name and `id/2`, for the switch records still stored from the migration (read nowhere);
    * link capabilities (c13 rule 5): each side sends `caps/0` in `hello`, and `topic_ready?/1,2` says whether a
      peer reads records (of a kind) at all.
  """

  alias Polianka.Records.Kinds

  @kind "switch"
  @proto "records/1"

  def kind, do: @kind

  @doc "Record id of the (retired) switch for `kind` on `topic`."
  @spec id(String.t(), String.t()) :: String.t()
  def id(kind, topic) when is_binary(kind) and is_binary(topic), do: kind <> ":" <> topic

  @doc "Owner identity of a topic's records."
  def owner(topic), do: "node:" <> topic

  @doc """
  Capability strings this build sends in `hello`: `"records/1"` (it can pull records by cursor) and
  `"records/1:<kind>"` for every kind in `Polianka.Records.Kinds`.
  """
  @spec caps() :: [String.t()]
  def caps, do: [@proto | Enum.map(Kinds.names(), &kind_cap/1)]

  def kind_cap(kind), do: @proto <> ":" <> kind

  @doc "True when a peer's `hello` capabilities say it reads records at all."
  @spec topic_ready?(Enumerable.t() | nil) :: boolean()
  def topic_ready?(nil), do: false
  def topic_ready?(hello_caps), do: Enum.member?(hello_caps, @proto)

  @doc "True when a peer's `hello` capabilities say it reads records of `kind`."
  @spec topic_ready?(Enumerable.t() | nil, String.t()) :: boolean()
  def topic_ready?(nil, _kind), do: false
  def topic_ready?(hello_caps, kind), do: topic_ready?(hello_caps) and Enum.member?(hello_caps, kind_cap(kind))
end
