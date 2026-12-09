defmodule PoliankaWeb.TableLayout do
  @moduledoc """
  Where each note and card lies on Lili's table, per user and the same on every device.

  One JSON document per user in the event store's meta table (`table:layout:<user>`): `{"t:<tid>": [x, y],
  "s:<sid>": [x, y]}`. Only items that were moved are stored; everything else gets the default layout. A save is
  refused as a whole when any item is malformed (an id that is not `t:`/`s:` + a short id, a coordinate that is
  not a finite number in range) and when the stored copy cannot be read, so a bad payload never overwrites it.
  A change broadcasts `{:table_layout, user, layout}` on `"table_layout"`.
  """

  require Logger

  @topic "table_layout"
  @max_entries 2_000
  @max_coord 1.0e6
  @id_re ~r/\A[ts]:[A-Za-z0-9_.\-]{1,80}\z/

  def topic, do: @topic

  @doc "The saved positions of `user`: `%{id => {x, y}}` (empty when nothing was saved or the store is unreachable)."
  def get(user) do
    case read(user) do
      {:ok, m} -> m
      :error -> %{}
    end
  end

  @doc """
  Save the positions in `items` (`[%{"id" => id, "x" => x, "y" => y}]`) over the stored ones.
  Returns `{:ok, layout}` or `{:error, :bad_item | :too_many | :full | :unavailable}`.
  """
  def put(user, items) when is_list(items) do
    with {:ok, parsed} <- parse(items) do
      :global.trans({{__MODULE__, key(user)}, self()}, fn -> merge(user, parsed) end)
    end
  end

  def put(_user, _), do: {:error, :bad_item}

  @doc "Parse a client payload into `%{id => {x, y}}`, or `{:error, reason}` when any item is malformed."
  def parse(items) when is_list(items) and length(items) <= @max_entries do
    Enum.reduce_while(items, {:ok, %{}}, fn it, {:ok, acc} ->
      case item(it) do
        {:ok, id, xy} -> {:cont, {:ok, Map.put(acc, id, xy)}}
        :error -> {:halt, {:error, :bad_item}}
      end
    end)
  end

  def parse(items) when is_list(items), do: {:error, :too_many}
  def parse(_), do: {:error, :bad_item}

  @doc "True for a table item id (`t:<topic id>` or `s:<session id>`)."
  def id?(id), do: is_binary(id) and Regex.match?(@id_re, id)

  defp item(%{"id" => id, "x" => x, "y" => y}) do
    if id?(id) and coord?(x) and coord?(y), do: {:ok, id, {x / 1, y / 1}}, else: :error
  end

  defp item(_), do: :error

  defp coord?(v), do: is_number(v) and abs(v) <= @max_coord

  defp merge(user, parsed) do
    case read(user) do
      {:ok, old} ->
        new = Map.merge(old, parsed)

        if map_size(new) > @max_entries do
          {:error, :full}
        else
          if new != old, do: save(user, new)
          {:ok, new}
        end

      :error ->
        {:error, :unavailable}
    end
  end

  defp save(user, m) do
    json = m |> Map.new(fn {k, {x, y}} -> {k, [x, y]} end) |> JSON.encode!()
    Polianka.Topic.store().meta_put(Polianka.Topic.store_name(), key(user), json)

    if Process.whereis(Polianka.PubSub),
      do: Phoenix.PubSub.broadcast(Polianka.PubSub, @topic, {:table_layout, to_string(user), m})

    :ok
  end

  defp read(user) do
    case Polianka.Topic.store().meta_get(Polianka.Topic.store_name(), key(user)) do
      {:ok, v} when is_binary(v) and v != "" -> decode(v)
      {:ok, _} -> {:ok, %{}}
      _ -> :error
    end
  catch
    kind, reason ->
      Logger.warning("table_layout: stored copy unreadable (#{inspect({kind, reason})})")
      :error
  end

  @doc false
  def decode(json) do
    case JSON.decode(json) do
      {:ok, %{} = m} ->
        {:ok,
         for {k, [x, y]} <- m, id?(k), coord?(x), coord?(y), into: %{} do
           {k, {x / 1, y / 1}}
         end}

      _ ->
        :error
    end
  end

  defp key(user), do: "table:layout:" <> (user |> to_string() |> String.slice(0, 80))
end
