defmodule PoliankaWeb.SidebarPrefs do
  @moduledoc """
  What Lili keeps in the sidebar, the same on every device: starred sessions, a picture per topic and one sentence per topic.

  One JSON document in the event store's meta table (`sidebar:prefs`), mirrored in `:persistent_term` so a sidebar rebuild costs no store call. A change broadcasts `{:side_prefs, prefs}` on
  the `"side_prefs"` PubSub topic so every open page (desk and phone) redraws at once. When the
  stored copy cannot be read, changes are refused rather than overwriting it with an empty one.
  """

  require Logger
  alias PoliankaWeb.Pics

  @key "sidebar:prefs"
  @cache {__MODULE__, :prefs}
  @topic "side_prefs"
  @note_max 140
  @max_entries 2_000
  @empty %{starred: [], pic: %{}, note: %{}}

  def topic, do: @topic
  def empty, do: @empty

  @doc "The current prefs (an empty set when nothing was saved or the store is unreachable)."
  def get do
    case ensure() do
      {:ok, p} -> p
      :error -> @empty
    end
  end

  @doc """
  The starred session ids, or `:error` when the stored copy cannot be read. A caller that refuses
  on a star treats `:error` as unknown, never as unstarred.
  """
  def starred_ids do
    case ensure() do
      {:ok, p} -> {:ok, p.starred}
      :error -> :error
    end
  end

  @doc "Star or unstar a session; returns the new prefs."
  def toggle_star(id), do: update(&Map.update!(&1, :starred, fn l -> toggle(l, to_string(id)) end))

  @doc "Set a topic's picture (`\"set/Name\"`); an unknown picture is refused."
  def set_pic(tid, pic) do
    cond do
      not good_id?(tid) -> {:error, :bad_id}
      not Pics.valid?(pic) -> {:error, :unknown_picture}
      full?(:pic, tid) -> {:error, :full}
      true -> update(&Map.update!(&1, :pic, fn m -> put_capped(m, to_string(tid), pic) end))
    end
  end

  @doc "Set a topic's one sentence; blank removes it."
  def set_note(tid, text) do
    text = text |> to_string() |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, @note_max)

    cond do
      not good_id?(tid) -> {:error, :bad_id}
      text != "" and full?(:note, tid) -> {:error, :full}
      true -> update(&Map.update!(&1, :note, fn m -> note_put(m, to_string(tid), text) end))
    end
  end

  # a new topic entry is refused (not dropped silently) once the stored map is full
  defp full?(field, tid) do
    case ensure() do
      {:ok, p} ->
        m = Map.fetch!(p, field)
        map_size(m) >= @max_entries and not is_map_key(m, to_string(tid))

      :error ->
        false
    end
  end

  defp note_put(m, tid, ""), do: Map.delete(m, tid)
  defp note_put(m, tid, text), do: put_capped(m, tid, text)

  # a topic id is short; a longer or empty one is not a topic, and the maps stay bounded
  defp good_id?(tid), do: is_binary(tid) and byte_size(tid) in 1..80

  defp put_capped(m, k, v), do: if(map_size(m) >= @max_entries and not is_map_key(m, k), do: m, else: Map.put(m, k, v))

  @doc "Prefs for one topic's rows: `%{pic: url, pic_id: id, note: text | nil}`."
  def topic_view(prefs, tid) do
    id = shipped(Map.get(prefs.pic, to_string(tid))) || Pics.default(tid)
    %{pic_id: id, pic: Pics.url(id), note: Map.get(prefs.note, to_string(tid))}
  end

  # A pick whose picture was later removed from the shipped set falls back to the default.
  defp shipped(nil), do: nil
  defp shipped(id), do: if(Pics.valid?(id), do: id)

  # ------------------------------------------------------------------ internals

  defp toggle(list, id), do: if(id in list, do: List.delete(list, id), else: list ++ [id])

  defp update(fun) do
    :global.trans({{__MODULE__, :update}, self()}, fn ->
      case ensure() do
        {:ok, p} ->
          new = fun.(p)
          if new != p, do: save(new)
          new

        :error ->
          {:error, :unavailable}
      end
    end)
  end

  defp save(p) do
    :persistent_term.put(@cache, p)
    persist()

    if Process.whereis(Polianka.PubSub),
      do: Phoenix.PubSub.broadcast(Polianka.PubSub, @topic, {:side_prefs, p})

    :ok
  end

  defp ensure do
    case :persistent_term.get(@cache, nil) do
      nil ->
        case read() do
          {:ok, p} ->
            :persistent_term.put(@cache, p)
            {:ok, p}

          :error ->
            :error
        end

      p ->
        {:ok, p}
    end
  end

  defp read do
    case Polianka.Topic.store().meta_get(Polianka.Topic.store_name(), @key) do
      {:ok, v} when is_binary(v) and v != "" -> decode(v)
      {:ok, _} -> {:ok, @empty}
      _ -> :error
    end
  catch
    kind, reason ->
      Logger.warning("side_prefs: stored copy unreadable (#{inspect({kind, reason})})")
      :error
  end

  @doc false
  def decode(json) do
    case JSON.decode(json) do
      {:ok, %{} = m} ->
        {:ok,
         %{
           starred: strs(m["starred"]),
           pic: smap(m["pic"]),
           note: smap(m["note"])
         }}

      _ ->
        :error
    end
  end

  defp strs(l) when is_list(l), do: l |> Enum.filter(&is_binary/1) |> Enum.uniq()
  defp strs(_), do: []
  defp smap(%{} = m), do: Map.filter(m, fn {k, v} -> is_binary(k) and is_binary(v) end)
  defp smap(_), do: %{}

  # the latest cached value is what gets written, so two quick clicks cannot land out of order
  defp persist do
    Polianka.Bg.start("side_prefs persist", fn ->
      Polianka.Topic.store().meta_put(
        Polianka.Topic.store_name(),
        @key,
        JSON.encode!(:persistent_term.get(@cache))
      )
    end)

    :ok
  end

  @doc false
  def reset_cache do
    :persistent_term.erase(@cache)
    :ok
  end
end
