defmodule PoliankaWeb.Pics do
  @moduledoc """
  The topic pictures under `priv/static/pics/<set>/<Name>.png`: CC0 pixel art from
  Ninja Adventure (characters, creatures, monsters), Superpowers (prehistoric, space),
  tstamborski/pixelart-icons (icons), Clint Bellanger's Tiny Creatures (wildlife, birds, fish,
  insects), ArlanTR's emoji (emoji) and Luca Pixel's game icons (ui), all CC0, see
  `priv/static/pics/LICENSE.txt`. Sources and the full picture list: `docs/topic-pictures.md`.
  The reef fish and the ants (fish, insects) are ARoachIFoundOnMyPillow's pixel fish and ant
  sprites, and the spiders (insects) are aman7's spider set; both CC0 on OpenGameArt.
  The alchemy symbols (alchemy) are Idylwild's Alchemical Codex, CC0 on OpenGameArt.
  The nature, symbols and puzzles pictures are Nieobie's Game Icon Pack, CC0 on GitHub.
  The smooth-* sets (bugs, birds, sea, science, abstract) are game-icons.net icons by Lorc,
  Delapouite, Cathelineau, Carl Olsen, Skoll and Lord Berandas, CC BY, recoloured to the
  palette.
  A picture id is `"<set>/<Name>"`; the set list is read from the directory at
  compile time.
  """

  @dir Path.expand("../../priv/static/pics", __DIR__)

  @labels %{
    "characters" => "Characters",
    "pixel-alchemy" => "Alchemy",
    "pixel-animals" => "Animals",
    "pixel-birds" => "Birds",
    "pixel-creatures" => "Creatures",
    "pixel-emoji" => "Emoji",
    "pixel-fish" => "Fish",
    "pixel-food" => "Food",
    "pixel-icons" => "Icons",
    "pixel-insects" => "Insects",
    "pixel-monsters" => "Monsters",
    "pixel-nature" => "Nature",
    "pixel-prehistoric" => "Prehistoric",
    "pixel-puzzles" => "Puzzles",
    "pixel-space" => "Space",
    "pixel-symbols" => "Symbols",
    "pixel-ui" => "UI",
    "pixel-things" => "Things",
    "pixel-wildlife" => "Wildlife",
    "smooth-abstract" => "Abstract",
    "smooth-birds" => "Bird icons",
    "smooth-bugs" => "Bug icons",
    "smooth-science" => "Science",
    "smooth-sea" => "Sea"
  }

  # The set list below is read at compile time: recompile when a set folder gains or loses a picture.
  for set <- Map.keys(@labels), do: @external_resource(Path.join(@dir, set))

  @sets (for {set, label} <- @labels, File.dir?(Path.join(@dir, set)) do
           names =
             Path.join(@dir, set)
             |> File.ls!()
             |> Enum.filter(&String.ends_with?(&1, ".png"))
             |> Enum.map(&Path.rootname/1)
             |> Enum.sort()

           {set, label, names}
         end)
        |> Enum.sort_by(fn {set, _, _} -> Map.keys(@labels) |> Enum.find_index(&(&1 == set)) end)

  @ids MapSet.new(for {set, _, names} <- @sets, n <- names, do: set <> "/" <> n)
  @defaults for {"characters", _, names} <- @sets, do: names |> Enum.map(&("characters/" <> &1))

  @doc "`[{set, label, [name]}]`, characters first."
  def sets, do: @sets

  def valid?(id), do: is_binary(id) and MapSet.member?(@ids, id)

  def url(id), do: "/static/pics/" <> URI.encode(id) <> ".png"

  @doc "The picture a topic shows until one is chosen: stable per topic id."
  def default(tid) do
    case List.flatten(@defaults) do
      [] -> nil
      l -> Enum.at(l, :erlang.phash2(to_string(tid), length(l)))
    end
  end
end
