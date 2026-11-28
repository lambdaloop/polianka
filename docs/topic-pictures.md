# Topic pictures: sources and picture list

The topic picker (`PoliankaWeb.Pics`, `lib/polianka_web/pics.ex`) reads each folder under `priv/static/pics/<set>/` at compile time. A picture id is `<set>/<Name>`, and the set's label comes from `@labels` in the same file. All pictures are 38x38 PNG tiles on the palette background (20,27,27), except the Food and Things sets, which are transparent and smaller.

Licences: CC0 1.0 for every set except the `smooth-*` sets, which are game-icons.net icons under CC BY 3.0 and need credit. The CC0 text for the first sets is in `priv/static/pics/LICENSE.txt`.

## Sets and sources

| Picker label | Folder | Pictures | Source | URL | Licence | Notes |
|---|---|---:|---|---|---|---|
| Characters | `characters` | 36 | Ninja Adventure, pixel-boy | https://pixel-boy.itch.io/ninja-adventure-asset-pack | CC0 1.0 (LICENSE.txt) | Original set (commit 5ee68804). |
| Animals | `pixel-animals` | 17 | Original set (commit 5ee68804) | not recorded | CC0 1.0 (LICENSE.txt) | Source pack not recorded in the repo. |
| Creatures | `pixel-creatures` | 86 | Original set (commit 5ee68804) | not recorded | CC0 1.0 (LICENSE.txt) | Source pack not recorded in the repo. |
| Food | `pixel-food` | 24 | Original set (commit 5ee68804) | not recorded | CC0 1.0 (LICENSE.txt) | Source pack not recorded in the repo. |
| Things | `pixel-things` | 60 | Original set (commit 5ee68804) | not recorded | CC0 1.0 (LICENSE.txt) | Source pack not recorded in the repo. |
| Monsters | `pixel-monsters` | 5 | Ninja Adventure monsters, via Superpowers asset packs | https://github.com/sparklinlabs/superpowers-asset-packs | CC0 1.0 | Monsters 16, 12, 9, 15, 18 of ninja-adventure/monsters, first frame scaled 2x. |
| Prehistoric | `pixel-prehistoric` | 9 | Superpowers asset packs, prehistoric-platformer | https://github.com/sparklinlabs/superpowers-asset-packs | CC0 1.0 | Stag.png was bat-1 (renamed). |
| Space | `pixel-space` | 10 | Superpowers asset packs, space-shooter | https://github.com/sparklinlabs/superpowers-asset-packs | CC0 1.0 | Backgrounds and items. |
| Icons | `pixel-icons` | 27 | tstamborski/pixelart-icons | https://github.com/tstamborski/pixelart-icons | CC0 1.0 | 27 of 304 icons chosen. |
| Emoji | `pixel-emoji` | 50 | Emojis in pixel art, ArlanTR | https://opengameart.org/content/emojis-in-pixel-art | CC0 1.0 | Names are the pack numbers E1 to E50. |
| UI | `pixel-ui` | 44 | 44 Game Icons Pixel Art, Luca Pixel | https://opengameart.org/content/44-game-icons-pixel-art | CC0 1.0 | Monochrome white icons, scaled to fit. |
| Insects | `pixel-insects` | 8 | Tiny Creatures (Bee, Caterpillar); 16x16 Ant Enemies, ARoachIFoundOnMyPillow (Ant, AntRed); spider set, aman7 (Spider1-4) | https://opengameart.org/content/tiny-creatures ; https://opengameart.org/content/16x16-ant-enemies ; https://opengameart.org/content/spider-set | CC0 1.0 | Spiders have dark bodies and read dim on the dark background. |
| Fish | `pixel-fish` | 14 | Tiny Creatures (FishBrown, FishGreen, FishGrey, FishOrange, FishPink); Fish (DB32), ARoachIFoundOnMyPillow (the other 9) | https://opengameart.org/content/tiny-creatures ; https://opengameart.org/content/fish-db32 | CC0 1.0 | The 9 reef fish are real species from the Fish DB32 pack. |
| Birds | `pixel-birds` | 7 | Tiny Creatures | https://opengameart.org/content/tiny-creatures | CC0 1.0 | Pigeon and Hawk were removed. |
| Wildlife | `pixel-wildlife` | 23 | Tiny Creatures | https://opengameart.org/content/tiny-creatures | CC0 1.0 | Mammals, reptiles, bats and turtles. |
| Alchemy | `pixel-alchemy` | 75 | Idylwild's Alchemical Codex, Idylwild | https://opengameart.org/content/idylwilds-alchemical-codex | CC0 1.0 | Gold 16px glyphs, scaled 2x. |
| Nature | `pixel-nature` | 68 | Nieobie's Game Icon Pack | https://github.com/Nieobie/game-icon-pack ; https://tyrbo.ai/free-game-assets/nieobie-game-icon-pack | CC0 1.0 | Animals, weather, plants and landscape, rendered from SVG. |
| Symbols | `pixel-symbols` | 19 | Nieobie's Game Icon Pack (11-symbols) | https://github.com/Nieobie/game-icon-pack | CC0 1.0 | Math symbols, rendered from SVG. |
| Puzzles | `pixel-puzzles` | 19 | Nieobie's Game Icon Pack (1-game) | https://github.com/Nieobie/game-icon-pack | CC0 1.0 | puzzle-01 to 12 and tetris pieces. |
| Bug icons | `smooth-bugs` | 14 | game-icons.net (game-icons/icons) | https://github.com/game-icons/icons ; https://game-icons.net | CC BY 3.0 | Authors per icon not recorded; see the note below. |
| Bird icons | `smooth-birds` | 8 | game-icons.net (game-icons/icons) | https://github.com/game-icons/icons ; https://game-icons.net | CC BY 3.0 | Authors per icon not recorded; see the note below. |
| Sea | `smooth-sea` | 7 | game-icons.net (game-icons/icons) | https://github.com/game-icons/icons ; https://game-icons.net | CC BY 3.0 | Authors per icon not recorded; see the note below. |
| Science | `smooth-science` | 13 | game-icons.net (game-icons/icons) | https://github.com/game-icons/icons ; https://game-icons.net | CC BY 3.0 | Authors per icon not recorded; see the note below. |
| Abstract | `smooth-abstract` | 8 | game-icons.net (game-icons/icons) | https://github.com/game-icons/icons ; https://game-icons.net | CC BY 3.0 | Authors per icon not recorded; see the note below. |
| **Total** | | **651** | | | | |

## Open source gaps

- Animals, Creatures, Food and Things come from the first commit (5ee68804). The repo does not say which pack each picture came from; `LICENSE.txt` names the Ninja Adventure set only.
- The `smooth-*` sets are game-icons.net icons by Lorc, Delapouite, Cathelineau, Carl Olsen, Skoll and Lord Berandas. The per-icon author is not recorded in the file names, so the CC BY credit currently names the group rather than each icon.
- The reef-fish picture names are the build's own, and the species they came from are not mapped to names.

## Picture lists

### Characters (`characters`, 36)

Boy, Cavegirl, Child, EggGirl, Eskimo, Flam, Hunter, Knight, KnightGold, Lion, MaskFrog, MaskRacoon, Master, Monk, Monkey, NinjaBlue, NinjaGreen, NinjaRed, NinjaYellow, Noble, OldMan, OldWoman, Pig, Princess, RobotGreen, RobotGrey, Samurai, Shaman, Skeleton, Spirit, Sultan, Tengu, Vampire, Villager, Villager3, Woman

### Animals (`pixel-animals`, 17)

Cat, CatBlack, CatCyclop, CatOrange, CatWhite, Cow, Dog, Dog2, DogBlack, DogOrange, DogYellow, Frog, Hamster, Hyena, LionCub, Racoon, WildBoar

### Creatures (`pixel-creatures`, 86)

Axolot, AxolotBlue, Bamboo, BambooYellow, Bear, Beast, Beast2, BlueBat, Butterfly, ButterflyBlue, Cyclope, Cyclope2, DemonCyclop, DemonCyclop2, Dragon, DragonBlue, DragonGreen, DragonYellow, Eye, Eye2, Fish, FishRed, Flam, Flam2, GiantBamboo, GiantBamboo2, GiantBlueSamurai, GiantFlam, GiantFrog, GiantFrog2, GiantRacoon, GiantRacoonGold, GiantRedSamurai, GiantSlime, GiantSlime2, GiantSpirit, GoldRacoon, GreenOctopus, Grey Trex, HeartGreen, HeartRed, KappaGreen, KappaRed, LanternGreen, LanternRed, Larva, Larva2, Lizard, Lizard2, Mole, Mole2, Mollusc, Mollusc2, Mouse, MouseBlack, Mushroom, Mushroom2, Octopus, Octopus2, Owl, Owl2, Panda, Racoon, RedOctopus, Reptile, Reptile2, Skull, SkullBlue, Slime, Slime2, Slime3, Slime4, Snake, Snake2, Snake3, Snake4, SpiderRed, SpiderYellow, Spirit, Spirit2, SquidGreen, SquidRed, TRex, TenguBlue, TenguRed, YellowsBat

### Food (`pixel-food`, 24)

Beaf, Calamari, Fish, FortuneCookie, Honey, Meat, Noodle, Nut, Nut2, Octopus, Onigiri, Seed1, Seed2, Seed3, SeedBig1, SeedBig2, SeedBig3, SeedLarge, SeedLargeWhite, Shrimp, Sushi, Sushi2, TeaLeaf, Yakitori

### Things (`pixel-things`, 60)

Anvil, Axe, Bag, BarCopper, BarGold, BarIron, BarMithril, BarPurple, BarSilver, BigTreasureChest, Book, Branch, Coin2, CrateEmpty, Dice 20, Dice 4, Dice 6, Dice 8, EmptyPot, GemGreen, GemPurple, GemRed, GemYellow, GoldCoin, GoldCup, GoldKey, Gourd, Grass, Hammer, Heart, Hoe, Hourglass, Letter, Letter2, Letter3, LifePot, LittleTreasureChest, Medipack, MilkPot, MoneyBag, PanFlute, Pickaxe, Rock, Scroll, ScrollEmpty, ScrollFire, ScrollIce, ScrollPlant, ScrollRock, ScrollThunder, Shovel, Sickle, SilverCoin, SilverCup, SilverKey, Stamp, Water, WaterPot, WateringCan, feather

### Monsters (`pixel-monsters`, 5)

Beetle, Jellyfish, Slug, Snake, Winged

### Prehistoric (`pixel-prehistoric`, 9)

CarnivorousPlant, Dragon, Insect, Lizard, Pterodactyl, Raptor, Stag, TRex, Turtle

### Space (`pixel-space`, 10)

Ball, BlackHole, Bubble, Gem, Meteor, Moon, Planet, Planet2, PowerUp, Star

### Icons (`pixel-icons`, 27)

Ant, Cloudy, Diamond, Dice, Earth, Eyes, Flower, GemFrame, GemFrameLarge, Grid, Heart, Lab, Lightbulb, Microchip, Peace, PingPong, Rainy, Ruler, StarRed, StarYellow, Stormy, Sunny, Thermometer, Tools, Umbrella, Wheel, YinYang

### Emoji (`pixel-emoji`, 50)

Emoji01, Emoji02, Emoji03, Emoji04, Emoji05, Emoji06, Emoji07, Emoji08, Emoji09, Emoji10, Emoji11, Emoji12, Emoji13, Emoji14, Emoji15, Emoji16, Emoji17, Emoji18, Emoji19, Emoji20, Emoji21, Emoji22, Emoji23, Emoji24, Emoji25, Emoji26, Emoji27, Emoji28, Emoji29, Emoji30, Emoji31, Emoji32, Emoji33, Emoji34, Emoji35, Emoji36, Emoji37, Emoji38, Emoji39, Emoji40, Emoji41, Emoji42, Emoji43, Emoji44, Emoji45, Emoji46, Emoji47, Emoji48, Emoji49, Emoji50

### UI (`pixel-ui`, 44)

A1, A2, A3, A4, Accept, Ban, Coins, Cursor, Diamond, Download, ExclamationMark, Exit, Feedback, Floppy, Heart, IconsHome, IconsTouch1, IconsTouch2, IconsTouch3, IconsTouch4, Key, Lens, Less, LightningThunderbolt, List, Microphone, More, No, NoSound, Pause, Phone, PowerIcons, Profile, Questionpoint, Repeat, Settings, Setup, ShareIcons, Sound, SoundIcons, Stop, Sweet, TimeIcons, Windowfull

### Insects (`pixel-insects`, 8)

Ant, AntRed, Bee, Caterpillar, Spider1, Spider2, Spider3, Spider4

### Fish (`pixel-fish`, 14)

Angel, Butterfly, FishBrown, FishGreen, FishGrey, FishOrange, FishPink, Grunt, Grunt2, Parrot, Tilapia, Wrasse, Wrasse2, Wrasse3

### Birds (`pixel-birds`, 7)

Chicken, Crow, Eagle, Emu, Falcon, Owl, Vulture

### Wildlife (`pixel-wildlife`, 23)

Bat, Bat2, Bear, Boar, Cow, Crocodile, Deer, Elephant, Frog, Giraffe, Goat, Lion, Lizard, Moose, PolarBear, Rabbit, Raccoon, Rhino, Sheep, Tiger, Turtle, Wolf, Zebra

### Alchemy (`pixel-alchemy`, 75)

Alchemy01, Alchemy02, Alchemy03, Alchemy04, Alchemy05, Alchemy06, Alchemy07, Alchemy08, Alchemy09, Alchemy10, Alchemy11, Alchemy12, Alchemy13, Alchemy14, Alchemy15, Alchemy16, Alchemy17, Alchemy18, Alchemy19, Alchemy20, Alchemy21, Alchemy22, Alchemy23, Alchemy24, Alchemy25, Alchemy26, Alchemy27, Alchemy28, Alchemy29, Alchemy30, Alchemy31, Alchemy32, Alchemy33, Alchemy34, Alchemy35, Alchemy36, Alchemy37, Alchemy38, Alchemy39, Alchemy40, Alchemy41, Alchemy42, Alchemy43, Alchemy44, Alchemy45, Alchemy46, Alchemy47, Alchemy48, Alchemy49, Alchemy50, Alchemy51, Alchemy52, Alchemy53, Alchemy54, Alchemy55, Alchemy56, Alchemy57, Alchemy58, Alchemy59, Alchemy60, Alchemy61, Alchemy62, Alchemy63, Alchemy64, Alchemy65, Alchemy66, Alchemy67, Alchemy68, Alchemy69, Alchemy70, Alchemy71, Alchemy72, Alchemy73, Alchemy74, Alchemy75

### Nature (`pixel-nature`, 68)

Animal, Bamboo, BambooShoots, Bear, Bulrush, Cactus, Cat, Cloud, Cloudy, Clover, Cow, Dog, Drought, Earthquake, Fire, Fish, Fish02, Flood, Flower, Flower02, Flower03, Fog, Forest, Forest02, Forest03, Fox, Grass, Hail, Horse, Jellyfish, Leaves, Lightning, Meteor, Mountain, Mouse, Night, Panda, Pig, Rabbit, Rain, Rain02, Rainbow, River, Sea, Sheep, Shrimp, Snowflake, Snowy, Star, Stone, Sun, Sun02, Temperature, TemperatureDown, TemperatureDown02, TemperatureUp, TemperatureUp02, Thunderstorm, Tree, Tree02, Tree03, Tree04, VolcanicEruption, Volcano, Water, Wind, Wolf, Wood

### Symbols (`pixel-symbols`, 19)

ApproximatelyEqualTo, Division, Division02, Equals, Function, GreaterThan, GreaterThanOrEqualTo, Infinity, LessThan, LessThanOrEqualTo, Minus, Multiplication, Multiplication02, Multiplication03, NotEqualTo, Percent, Pi, Plus, SquareRoot

### Puzzles (`pixel-puzzles`, 19)

Puzzle01, Puzzle02, Puzzle03, Puzzle04, Puzzle05, Puzzle06, Puzzle07, Puzzle08, Puzzle09, Puzzle10, Puzzle11, Puzzle12, TetrisI, TetrisJ, TetrisL, TetrisO, TetrisS, TetrisT, TetrisZ

### Bug icons (`smooth-bugs`, 14)

Ant, Bee, BeetleShell, Butterfly, Caterpillar, Dragonfly, EarthWorm, Fly, FlyingBeetle, Ladybug, ScarabBeetle, Snail, SpiderAlt, WaspSting

### Bird icons (`smooth-birds`, 8)

Chicken, Duck, EagleHead, Owl, ParrotHead, Penguin, Raven, Swan

### Sea (`smooth-sea`, 7)

Crab, Octopus, SeaTurtle, SharkFin, Squid, Turtle, WhaleTail

### Science (`smooth-science`, 13)

Atom, AtomCore, BubblingFlask, CometSpark, CrystalBall, Galaxy, Magnet, Microscope, Orbit, PlanetCore, RingedPlanet, RocketFlight, Telescope

### Abstract (`smooth-abstract`, 8)

BigWave, BugNet, FishingNet, Molecule, SpiderWeb, TornadoDiscs, Vortex, WaveCrest

## Adding a set

1. Put 38x38 PNG tiles in `priv/static/pics/<new-set>/<Name>.png`.
2. Add `"<new-set>" => "<Label>"` to `@labels` in `lib/polianka_web/pics.ex`, and credit the source in its moduledoc.
3. Rebuild: the set list is read at compile time, so a new folder needs a rebuild (the `@external_resource` loop in `pics.ex` recompiles when a set folder changes).
