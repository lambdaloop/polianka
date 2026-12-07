defmodule Polianka.Records.Link do
  @moduledoc """
  Records over the topic link, node side (lane G, answers.md G6b). One process on a topic node:

    * pull: hub-store records addressed to this node, changed after the node's cursor, are written into the node
      store as they are (same ids, writer, version, state; seq is local) with the `{:copy, record}` op as writer
      `copy:hub`. Addressed means owner `node:<topic>` (any kind, any half), or `topic == <topic>` for a kind
      registered with `pull_kinds/1` (default `message`, `session_settings`). The cursor is stored in the node store
      (`Store.cursor(store, "records_link", "hub")`) in the same write as the copies.
    * push: node-store records owned by `node:<topic>` in the halves the node writes are sent to the hub, which
      stores them with the same copy op (writer `copy:node:<topic>`): `seen` halves the node wrote, and requests
      past `new` (a request keeps its sender as writer; the node, its owner, only moves it on, and a sender's
      cancel copied from the hub goes back unchanged). A record the hub already has at the same version writes
      nothing, so copies going back and forth settle.

  Both run every `every_ms` (default 2 s) and on `poke/1`. Under the records rollback flag, or when the hub lacks
  the `ask` cap (`:no_cap`), the process idles. While every kind of the topic is switched `old` it only follows the
  hub's `switch` records owned by `node:<topic>` (cursor `"records_link"` / `"hub_switch"`), so a flip stored at the
  hub reaches the node; once one is not `old` the full pull and push start in the same run.
  A pulled request never replaces a local copy that is already final in another state (a sender's cancel at the
  hub does not undo a delivery the node finished). Deleted records (forget) are not carried: each side forgets its own.

  This is the only hub-to-node transport of records; the `message` kind rides it (it replaced lane D1's
  `MessagePull`).

  Other lanes register the topic-scoped kinds their node reconcilers need:

      Polianka.Records.Link.pull_kinds(["message"])
  """
  use GenServer
  require Logger

  alias Polianka.Records.{Record, Store, Switch}
  alias Polianka.TopicNode.Link, as: TopicLink

  @reader "records_link"
  @default_kinds ~w(message session_settings)
  @pages 10
  @limit 500
  @switch_source "hub_switch"

  @doc "Register topic-scoped kinds pulled from the hub by every topic node (owner-addressed records always are)."
  @spec pull_kinds([String.t()]) :: :ok
  def pull_kinds(kinds) when is_list(kinds) do
    :persistent_term.put({__MODULE__, :kinds}, Enum.uniq(pulled_kinds() ++ kinds))
  end

  @doc "The topic-scoped kinds pulled from the hub."
  @spec pulled_kinds() :: [String.t()]
  def pulled_kinds, do: :persistent_term.get({__MODULE__, :kinds}, @default_kinds)

  @doc "Options: `store`, `topic`, `link` (the `Polianka.TopicNode.Link` server), `every_ms`, `name`."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Run a pull and a push now (after a local write a node reconciler wants the hub to see)."
  def poke(server \\ __MODULE__), do: GenServer.cast(server, :poke)

  @doc "Run a pull and a push and wait: `%{pulled: n, pushed: n}` or `{:error, reason}` (tests, pages)."
  def sync(server \\ __MODULE__, timeout \\ 60_000), do: GenServer.call(server, :sync, timeout)

  @impl true
  def init(opts) do
    st = %{
      store: Keyword.fetch!(opts, :store),
      topic: Keyword.fetch!(opts, :topic),
      link: Keyword.get(opts, :link, TopicLink),
      every: Keyword.get(opts, :every_ms, 2_000)
    }

    schedule(st)
    {:ok, st}
  end

  @impl true
  def handle_call(:sync, _from, st), do: {:reply, run(st), st}

  @impl true
  def handle_cast(:poke, st) do
    run(st)
    {:noreply, st}
  end

  @impl true
  def handle_info(:tick, st) do
    run(st)
    schedule(st)
    {:noreply, st}
  end

  defp schedule(%{every: ms}), do: Process.send_after(self(), :tick, ms)

  defp run(st) do
    cond do
      Switch.rollback?() -> {:error, :rollback}
      active?(st) -> sync_now(st)
      true -> follow_switches(st)
    end
  end

  # every kind old: carry only the switch records the hub stores for this node, then start if one left old
  defp follow_switches(st) do
    cursor = Store.cursor(st.store, @reader, @switch_source)
    args = %{"owner" => Switch.owner(st.topic), "cursor" => cursor, "kinds" => [Switch.kind()], "limit" => @limit}

    with {:ok, %{"records" => maps, "cursor" => next}} when is_integer(next) <-
           TopicLink.ask(st.link, "records_since", args),
         {:ok, _} <- store_copies(st, decode(maps), next, @switch_source) do
      if active?(st), do: sync_now(st), else: {:error, :old}
    else
      :no_cap -> {:error, :no_cap}
      _ -> {:error, :old}
    end
  end

  # old mode stays as it was: nothing is carried until a kind of this topic is switched off old
  defp active?(st) do
    st.store |> Switch.table(st.topic) |> Map.get(st.topic, %{}) |> Map.values() |> Enum.any?(&(&1 != "old"))
  end

  defp sync_now(st) do
    with {:ok, pulled} <- pull(st, Store.cursor(st.store, @reader, "hub"), 0, @pages),
         {:ok, pushed} <- push(st) do
      %{pulled: pulled, pushed: pushed}
    else
      :no_cap ->
        {:error, :no_cap}

      {:error, why} = e ->
        Logger.debug("records link #{st.topic}: #{inspect(why, limit: 5)}")
        e
    end
  end

  # ---- pull ----

  defp pull(_st, _cursor, n, 0), do: {:ok, n}

  defp pull(st, cursor, n, pages) do
    args = %{"cursor" => cursor, "kinds" => pulled_kinds(), "limit" => @limit}

    with {:ok, %{"records" => maps, "cursor" => next}} when is_integer(next) <-
           TopicLink.ask(st.link, "records_pull", args),
         {:ok, written} <- store_copies(st, decode(maps), next, "hub") do
      if next > cursor and length(maps) >= @limit,
        do: pull(st, next, n + written, pages - 1),
        else: {:ok, n + written}
    else
      {:ok, other} -> {:error, {:bad_answer, other}}
      e -> e
    end
  end

  defp decode(maps), do: for(m <- maps, {:ok, r} <- [Record.from_map(m)], do: r)

  # one write with the cursor; a batch with a refused copy is redone one by one (the refused ones logged)
  defp store_copies(st, recs, next, source) do
    recs = Enum.reject(recs, &final_here?(st, &1))
    ops = Enum.map(recs, &{:copy, &1}) ++ [{:cursor, @reader, source, next}]

    case Store.write(st.store, "copy:hub", ops) do
      {:ok, written} ->
        {:ok, length(written)}

      {:error, _} ->
        written =
          Enum.count(recs, fn r ->
            case Store.write(st.store, "copy:hub", [{:copy, r}]) do
              {:ok, w} ->
                w != []

              e ->
                Logger.warning("records link #{st.topic}: copy of #{r.kind}:#{r.id} refused: #{inspect(e)}")
                false
            end
          end)

        with :ok <- Store.put_cursor(st.store, @reader, source, next), do: {:ok, written}
    end
  end

  # a request final here (the node delivered it) keeps its state against a hub copy in another state
  defp final_here?(st, %Record{half: "request"} = r) do
    case Store.get(st.store, r.kind, r.id, "request") do
      %Record{} = mine -> Record.final?(mine) and mine.state != r.state
      nil -> false
    end
  end

  defp final_here?(_st, _r), do: false

  # ---- push ----

  defp push(st) do
    cursor = Store.cursor(st.store, @reader, "local")
    {recs, next} = Store.since(st.store, cursor, [owner: Switch.owner(st.topic)], 200)

    me = Switch.owner(st.topic)
    # only what this node wrote: copies pulled from the hub (its requests, its wanted halves) stay put
    out = Enum.filter(recs, &pushed?(&1, me))

    cond do
      next == cursor ->
        {:ok, 0}

      out == [] ->
        with :ok <- Store.put_cursor(st.store, @reader, "local", next), do: {:ok, 0}

      true ->
        args = %{"records" => Enum.map(out, &Record.to_map/1)}

        # a refusal is final (the hub checked the record against its pair), so it is logged and passed; an
        # unanswered push keeps the cursor and is sent again
        with {:ok, %{"acked" => acked} = ans} <- TopicLink.ask(st.link, "records_push", args),
             :ok <- Store.put_cursor(st.store, @reader, "local", next) do
          for bad <- ans["refused"] || [],
              do: Logger.warning("records link #{st.topic}: hub refused #{inspect(bad, limit: 5)}")

          {:ok, length(acked)}
        else
          {:ok, other} -> {:error, {:bad_answer, other}}
          e -> e
        end
    end
  end

  defp pushed?(%Record{half: "seen", writer: w}, me), do: w == me
  defp pushed?(%Record{half: "request", state: s}, _me), do: s != "new"
  defp pushed?(_r, _me), do: false
end
