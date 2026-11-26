defmodule Polianka.Boundary.Ledger do
  @moduledoc """
  Boundary parser for text fields that agents and the importer write into ledger entries, done-when
  items, report results and tool arguments. They arrive as a string, a number, an atom, a map
  (`{"text", ...}`), or a list of those, and are never trusted to be a string. Each function
  returns `{:ok, value}` or `{:error, reason}` and never raises, so callers match on the result
  instead of calling `to_string/1` on a raw value.
  """

  @text_keys ~w(text summary title reason)
  @takeaway_max 800
  @goal_states ~w(open done dropped)

  @type error :: {:unreadable, atom()}

  @doc """
  The text of a field as one line: blank-collapsed and trimmed. A map reads its first of `text`,
  `summary`, `title`, `reason`, a list joins its readable items with `; `. `nil` is `""`.
  """
  @spec parse_text(term()) :: {:ok, String.t()} | {:error, error()}
  def parse_text(v), do: read(v, &collapse/1)

  @doc """
  The `why` of a ledger entry: `{:ok, text}` trimmed with its line breaks kept, `""` when absent
  (maps and lists read as in `parse_text/1`).
  """
  @spec parse_why(term()) :: {:ok, String.t()} | {:error, error()}
  def parse_why(v), do: read(v, &String.trim/1)

  @doc "A report result line (the takeaway): one line, at most 800 characters, `\"\"` when absent."
  @spec parse_takeaway(term()) :: {:ok, String.t()} | {:error, error()}
  def parse_takeaway(v) do
    with {:ok, s} <- parse_text(v), do: {:ok, String.slice(s, 0, @takeaway_max)}
  end

  @doc """
  A done-when item as `%{"text", "state" => open|done|dropped}` plus the keys `id need note evidence`
  when present. Reads a bare string, a legacy `[text, done]` pair or `[text]`, and an item map.
  """
  @spec parse_done_when(term()) :: {:ok, %{required(String.t()) => term()}} | {:error, error()}
  def parse_done_when([t, d | _]),
    do:
      with(
        {:ok, text} <- raw_text(t),
        do: {:ok, %{"text" => text, "state" => if(d in [nil, false, 0], do: "open", else: "done")}}
      )

  def parse_done_when([t]), do: with({:ok, text} <- raw_text(t), do: {:ok, %{"text" => text, "state" => "open"}})

  def parse_done_when(%{} = m) when not is_struct(m) do
    with {:ok, text} <- raw_text(m["text"]) do
      st =
        cond do
          m["state"] in @goal_states -> m["state"]
          m["done"] not in [nil, false, 0] -> "done"
          true -> "open"
        end

      {:ok,
       m
       |> Map.take(~w(id need note evidence))
       |> Map.reject(fn {_, v} -> v in [nil, ""] end)
       |> Map.merge(%{"text" => text, "state" => st})}
    end
  end

  def parse_done_when(x), do: with({:ok, text} <- raw_text(x), do: {:ok, %{"text" => text, "state" => "open"}})

  # an item text keeps its inner spacing (only the one-line fields collapse it)
  defp raw_text(v) when is_binary(v), do: {:ok, v}
  defp raw_text(v), do: parse_text(v)

  defp read(nil, _), do: {:ok, ""}
  defp read(v, norm) when is_binary(v), do: {:ok, norm.(v)}
  defp read(v, norm) when is_number(v) or is_atom(v), do: {:ok, norm.(to_string(v))}

  defp read(%{} = m, norm) when not is_struct(m) do
    case Enum.find_value(@text_keys, fn k -> m[k] not in [nil, ""] && m[k] end) do
      nil -> {:ok, ""}
      v -> read(v, norm)
    end
  end

  defp read(l, norm) when is_list(l) do
    {:ok,
     l
     |> Enum.flat_map(fn x ->
       case read(x, norm) do
         {:ok, ""} -> []
         {:ok, s} -> [s]
         {:error, _} -> []
       end
     end)
     |> Enum.join("; ")}
  end

  defp read(v, _), do: {:error, {:unreadable, kind(v)}}

  defp collapse(s), do: s |> String.split() |> Enum.join(" ")

  defp kind(v) when is_tuple(v), do: :tuple
  defp kind(v) when is_pid(v), do: :pid
  defp kind(v) when is_reference(v), do: :reference
  defp kind(v) when is_function(v), do: :function
  defp kind(v) when is_map(v), do: :struct
  defp kind(_), do: :other
end
