defmodule Polianka.ContextRef do
  @moduledoc """
  jcode appends `[context-ref: m00175]` labels (or the sized form
  `[context-ref: m00175 · 8.2K bash]`) to messages so the model can name fold ranges.
  They are model-facing metadata: drop them, and the whitespace before them, from
  everything shown in the hub. Port of polianka ext/host/jcode-map.ts (8bac3c9).

  `push/2` + `flush/1` are the streaming form: a tag can arrive cut across deltas,
  so a tail that could still grow into a tag is held back (at most ~85 chars) until
  it completes (dropped) or turns out to be ordinary text (released). A fragment still
  unfinished when the stream ends can only be a cut-off tag: `flush/1` drops it.
  """

  # the number may carry letters too (a label like m06065b is still a label): digits first, then up to 20 alnum
  @tag "\\[context-ref: m\\d[0-9A-Za-z]{0,20}(?: · [^\\]\\n\\[]{1,48})?\\]"
  @trailing Regex.compile!("\\s*(?:#{@tag}\\s*)+$", "u")
  @tag_re Regex.compile!("[ \\t]*#{@tag}", "u")
  @open "[context-ref: m"
  @hold_ws 8
  @hold_digits 24
  @hold_sized 52
  @sized_prefix Regex.compile!(
                  "^\\d[0-9A-Za-z]{0,#{@hold_digits - 1}}(?: (?:·(?: [^\\]\\n\\[]{0,#{@hold_sized - 3}})?)?)?$",
                  "u"
                )

  @doc "Remove every context-ref label from a finished text."
  def strip(text) when is_binary(text) do
    if String.contains?(text, "[context-ref: m") do
      text |> then(&Regex.replace(@trailing, &1, "")) |> then(&Regex.replace(@tag_re, &1, ""))
    else
      text
    end
  end

  def strip(other), do: other

  @doc "Strip every string inside a map or list (keys kept, structs left alone). Used on ingress and on read, so no field carries a label."
  def strip_deep(s) when is_binary(s), do: strip(s)
  def strip_deep(%_{} = s), do: s
  def strip_deep(%{} = m), do: Map.new(m, fn {k, v} -> {k, strip_deep(v)} end)
  def strip_deep(l) when is_list(l), do: Enum.map(l, &strip_deep/1)
  def strip_deep(other), do: other

  @doc "Feed one delta with the held tail; returns `{safe_text, held}`."
  def push(held, chunk) when is_binary(held) and is_binary(chunk) do
    buf = Regex.replace(@tag_re, held <> chunk, "")
    chars = String.graphemes(buf)
    n = length(chars)
    start = max(0, n - @hold_ws - String.length(@open) - @hold_digits - @hold_sized)

    cut =
      Enum.find(start..max(n - 1, 0)//1, n, fn i -> n > 0 and could_become?(chars |> Enum.drop(i) |> Enum.join()) end)

    {chars |> Enum.take(cut) |> Enum.join(), chars |> Enum.drop(cut) |> Enum.join()}
  end

  @doc "End of stream: whatever is still held can only be a cut-off tag (or the whitespace before one)."
  def flush(_held), do: ""

  defp could_become?(s) do
    r = String.trim_leading(s, " ") |> trim_tabs()
    ws = String.length(s) - String.length(r)

    cond do
      ws > @hold_ws ->
        false

      r == "" ->
        ws > 0

      String.length(r) <= String.length(@open) ->
        String.starts_with?(@open, r)

      true ->
        rest = String.slice(r, String.length(@open)..-1//1)
        String.starts_with?(r, @open) and (rest == "" or Regex.match?(@sized_prefix, rest))
    end
  end

  defp trim_tabs(s),
    do: s |> String.trim_leading(" ") |> String.trim_leading("\t") |> then(&if(&1 == s, do: s, else: trim_tabs(&1)))
end
