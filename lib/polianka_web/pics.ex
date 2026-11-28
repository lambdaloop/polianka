defmodule PoliankaWeb.Pics do
  @moduledoc """
  The topic pictures under `priv/static/pics/<set>/<Name>.png`: CC0 pixel art from
  Ninja Adventure (characters, creatures, monsters & dinos), Superpowers (monsters & dinos,
  space & science), tstamborski/pixelart-icons (icons), Clint Bellanger's Tiny Creatures (animals,
  birds, sea life, insects), ArlanTR's emoji (emoji) and Luca Pixel's game icons (ui), all CC0, see
  `priv/static/pics/LICENSE.txt`. Sources and the full picture list: `docs/topic-pictures.md`.
  The reef fish (sea life) and the ants (insects) are ARoachIFoundOnMyPillow's pixel fish and ant
  sprites, and the spiders (insects) are aman7's spider set; both CC0 on OpenGameArt.
  The alchemy symbols (Alchemy) are Idylwild's Alchemical Codex, CC0 on OpenGameArt.
  The nature, symbols and puzzles pictures are Nieobie's Game Icon Pack, CC0 on GitHub.
  The smooth icons in the Insects, Birds, Sea life, Space & science and Shapes & abstract sets
  are game-icons.net icons by Lorc, Delapouite, Cathelineau, Carl Olsen, Skoll and Lord
  Berandas, CC BY, recoloured to the palette.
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
    "pixel-fish" => "Sea life",
    "pixel-food" => "Food",
    "pixel-icons" => "Icons",
    "pixel-insects" => "Insects",
    "pixel-monsters" => "Monsters & dinos",
    "pixel-nature" => "Nature",
    "pixel-puzzles" => "Puzzles",
    "pixel-space" => "Space & science",
    "pixel-symbols" => "Shapes & abstract",
    "pixel-things" => "Things",
    "pixel-ui" => "UI"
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
