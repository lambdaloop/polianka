defmodule Polianka.Pages.PageCursor do
  @moduledoc """
  A session page's place in its home's transcript view (`Polianka.Pages.Views`).

  The page keeps the view seq it last applied. Every pull (a timer, and any hint) reads the changes after that
  seq for its session and moves the cursor to the last one read. A lost hint or a slow event only delays the
  page until the next pull: it never leaves a hole, because the cursor only moves past rows it has read.

  Works only when the `page` switch for the session's topic is not `"old"` and the view tables exist; otherwise
  `start/3` returns `nil` and the page keeps its event-driven refresh alone.
  """
  alias Polianka.Pages.Views
  alias Polianka.Records.Switch

  @kind "page"

  defstruct [:store, :topic, :session, cursor: 0, pulls: 0, changes: 0]

  @type t :: %__MODULE__{
          store: term,
          topic: String.t(),
          session: String.t(),
          cursor: integer,
          pulls: integer,
          changes: integer
        }

  @doc "Pull period, in ms (`config :polianka, :page_pull_ms`)."
  def tick_ms, do: Polianka.Config.get(:page_pull_ms)

  @doc "The store a page reads: the home store of the node serving it."
  def store, do: Polianka.Config.get(:page_store) || Polianka.Topic.store_name()

  @doc """
  A cursor at the view's current seq, or `nil` when `topic`'s page switch is `"old"`, the tables are missing or
  the store does not answer. The caller has just read the page, so it starts from now.
  """
  @spec start(term, String.t() | nil, String.t()) :: t | nil
  def start(store, topic, session) do
    with true <- is_binary(topic) and on?(store, topic),
         true <- Views.present?(store),
         {:ok, seq} <- Views.seq(store) do
      %__MODULE__{store: store, topic: topic, session: session, cursor: seq}
    else
      _ -> nil
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:page_cursor_start, kind, reason, nil)
  end

  @doc "True when `topic`'s page switch is shadow or new."
  def on?(store, topic) do
    Switch.mode(store, @kind, topic) != "old"
  catch
    kind, reason -> Polianka.Safe.fallback(:page_cursor_on, kind, reason, false)
  end

  @doc """
  Read the changes after the cursor. `{:changed, cursor, changes}` when there were any (the caller re-reads its
  window), `{:same, cursor}` when none, `{:error, cursor, reason}` when the read failed (cursor unchanged: the
  next pull reads the same rows again), `:off` once the switch went back to `"old"` (the page stops pulling).
  """
  @spec pull(t, keyword) :: {:changed, t, [Views.change()]} | {:same, t} | {:error, t, term} | :off
  def pull(%__MODULE__{} = c, opts \\ []) do
    c = %{c | pulls: c.pulls + 1}

    case on?(c.store, c.topic) && Views.since(c.store, c.session, c.cursor, opts) do
      false -> :off
      {:ok, [], _} -> {:same, c}
      {:ok, changes, next} -> {:changed, advance(c, changes, next), changes}
      {:error, r} -> {:error, c, r}
    end
  catch
    k, r -> {:error, c, {k, r}}
  end

  @doc false
  # never backwards: a stale read (an older pool connection) cannot undo a newer one
  def advance(%__MODULE__{} = c, changes, next),
    do: %{c | cursor: max(c.cursor, next), changes: c.changes + length(changes)}
end
