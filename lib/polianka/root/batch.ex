defmodule Polianka.Root.Batch do
  @moduledoc """
  Pure text of a manager batch (extracted from `MgrQueue`): what needs the manager first, then what is for information.
  Grouping windows stay in `Polianka.Root.MgrQueue`.
  """
  alias Polianka.Root.Text

  defp cap(s, n), do: if(Text.js_length(s) > n, do: Text.js_slice(s, n - 1) <> "…", else: s)

  def digest_text(items) do
    {needs, fyi} = Enum.split_with(items, & &1["needs"])
    fmt = &cap(String.replace(&1["line"], ~r/\s+/u, " "), 240)

    lines = fn xs ->
      Enum.map(Enum.take(xs, 8), fmt) ++ if(length(xs) > 8, do: ["…and #{length(xs) - 8} more"], else: [])
    end

    out =
      if needs != [] do
        [n0 | _] = needs

        head =
          cond do
            length(needs) > 1 -> "#{length(needs)} things need the manager"
            n0["kind"] == "report" -> "#{to_s((n0["item"] || %{})["name"] || "a session")} needs the manager"
            true -> "1 thing needs the manager"
          end

        [
          "[polianka] #{head} (blocked, failed, aborted, not run, landed or ready to deploy, or asked for you via next: manager). Act on it: deploy, start the next build, or relay to Lili in one line:"
        ] ++
          lines.(needs) ++
          if(fyi != [],
            do: ["", "Also, for information (no action unless one changes a plan):"] ++ lines.(fyi),
            else: []
          )
      else
        [
          "[polianka] #{length(fyi)} update#{if length(fyi) == 1, do: "", else: "s"} for you, for information. Act only if one changes a plan or needs a relay to Lili; if none does, end your turn without text:"
        ] ++
          lines.(fyi)
      end

    Enum.join(out, "\n")
  end

  defp to_s(v) when is_binary(v), do: v
  defp to_s(v), do: inspect(v)
end
