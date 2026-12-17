defmodule Polianka.Human do
  @moduledoc """
  What the hub calls its human: the `user_display_name` config key (env `POLIANKA_USER_DISPLAY_NAME`).

  Unset, the UI says "you" and text agents read says "the user" (the header of a message the human sent reads
  `[User · <time>Z]`). Hub text was written with the name "Lili" in it: `sub/1` and `ui_sub/1` put the configured
  rendering in its place where the text leaves the hub, and change nothing when the name is "Lili". Lowercase `lili`
  (the stored actor, by and needs tokens) is never touched.

      Polianka.Human.sub("Lili approved fix F3. Ask Lili.")
      #=> "The user approved fix F3. Ask the user."   (name unset)
  """

  @written "Lili"

  @doc "The configured name, or nil."
  def name do
    case Polianka.Config.get(:user_display_name) do
      n when is_binary(n) -> if String.trim(n) == "", do: nil, else: String.trim(n)
      _ -> nil
    end
  end

  @doc "The human as the UI addresses them: the name, else \"you\"."
  def ui, do: name() || "you"

  @doc "The human as agent-facing text names them: the name, else \"the user\"."
  def agent, do: name() || "the user"

  @doc "The name in the header of a message the human sent: the name, else \"User\"."
  def header_name, do: name() || "User"

  @doc "`word` with its first letter in upper case."
  def cap(<<c::utf8, rest::binary>>), do: String.upcase(<<c::utf8>>) <> rest
  def cap(other), do: other

  @doc "Agent-facing text with the written name replaced by `agent/0` (and its message headers by `header_name/0`)."
  def sub(text) when is_binary(text), do: replace(text, name(), agent(), agent() <> "'s")
  def sub(other), do: other

  @doc ~s[UI text with the written name replaced by `ui/0`: "you", "your".]
  def ui_sub(text) when is_binary(text) do
    case name() do
      nil -> replace(text, nil, "you", "your")
      n -> replace(text, n, n, n <> "'s")
    end
  end

  def ui_sub(other), do: other

  @doc "True when `text` starts with a human message header (`[<name> · <time>Z]`), whatever the name."
  def header?(text) when is_binary(text), do: Regex.match?(header_re(), text)
  def header?(_), do: false

  @doc "A regex matching a human message header and the blank space after it at the start of a text."
  def header_re, do: ~r/\A\[[^\]\n·]{1,60} · \d{4}-\d\d-\d\d \d\d:\d\dZ\]\s*/u

  defp replace(text, @written, _who, _whose), do: text

  defp replace(text, _name, who, whose) do
    if String.contains?(text, @written) do
      text
      |> String.replace("[" <> @written <> " · ", "[" <> header_name() <> " · ")
      |> replace_words(who, whose)
    else
      text
    end
  end

  defp replace_words(text, who, whose) do
    ~r/\bLili(?:'s)?\b/u
    |> Regex.split(text, include_captures: true)
    |> Enum.reduce({[], ""}, fn part, {acc, before} ->
      case part do
        @written <> "'s" -> {[word(whose, before) | acc], tail(before <> part)}
        @written -> {[word(who, before) | acc], tail(before <> part)}
        _ -> {[part | acc], tail(before <> part)}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  # only the end of the text before a word decides its case: keep a short tail
  defp tail(s), do: if(byte_size(s) > 80, do: String.slice(s, -80, 80), else: s)

  defp word(w, before), do: if(sentence_start?(before), do: cap(w), else: w)

  defp sentence_start?(before) do
    gap = Regex.run(~r/[\s*("'`#>\-]*\z/u, before) |> hd()
    rest = binary_part(before, 0, byte_size(before) - byte_size(gap))
    rest == "" or String.contains?(gap, "\n") or String.ends_with?(rest, [".", "!", "?", ":"])
  end
end
