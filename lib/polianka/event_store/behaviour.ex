defmodule Polianka.EventStore.Behaviour do
  @moduledoc """
  The public contract of `Polianka.EventStore` as the core uses it (item 16 of the safety changes).
  `store` is the store process (pid or registered name). Tests replace the store with
  `Polianka.EventStoreMock` (Mox) wherever the caller takes the function or module as an option,
  for example the tool handler `:checkpoint_get` and `:checkpoint_put` options.
  """

  @type store :: GenServer.server()
  @type topic :: String.t()
  @type event :: map()
  @type result :: :ok | {:ok, term()} | {:error, term()}

  @doc "Append events to a topic."
  @callback append(store(), topic(), [event()], timeout()) :: {:ok, term()} | {:error, term()}

  @doc "Append events and upsert entity rows `{kind, id, topic, map}` in one commit."
  @callback append_with_entities(store(), topic(), [event()], [tuple()], timeout()) :: {:ok, term()} | {:error, term()}

  @doc "Read a checkpoint: `{seq, term}`, nil when there is none."
  @callback checkpoint_get(store(), key :: String.t()) :: {non_neg_integer(), term()} | nil | {:error, term()}

  @doc "Write a checkpoint."
  @callback checkpoint_put(store(), key :: String.t(), seq :: non_neg_integer(), term(), timeout()) :: result()

  @doc "Upsert a batch of entity rows."
  @callback entity_put_many(store(), [tuple()], timeout()) :: result()

  @doc "Read a meta value."
  @callback meta_get(store(), key :: String.t(), timeout()) :: term()

  @doc "Write a meta value."
  @callback meta_put(store(), key :: String.t(), value :: term(), timeout()) :: result()

  @doc "Store info map."
  @callback info(store(), timeout()) :: map() | {:error, term()}

  @doc "Block until the store has opened."
  @callback await_ready(store(), timeout()) :: :ok | {:error, term()}
end
