defmodule Mix.Tasks.Polianka.ImportPi do
  @shortdoc "Import a pi topic into a jcode root home"
  @moduledoc """
      mix polianka.import_pi --folder DIR --topic NAME [--home DIR]

  Finds the pi topic `NAME` recorded for folder `DIR` and seeds a jcode root home from it
  (`Polianka.Pi.Switch.prepare_jcode_root/4`): the conversation becomes a jcode session, pi's
  cost goes to `polianka-cost.json`, `topic.json` records the identity and pi's model.
  The home defaults to `Polianka.Paths.root_home/2` (`<state>/jcode/<hash>`). Run it again to
  copy what pi added since. The application is not started.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, _, invalid} = OptionParser.parse(args, strict: [folder: :string, topic: :string, home: :string])
    if invalid != [], do: Mix.raise("invalid options: #{inspect(invalid)}")
    folder = opts[:folder] || Mix.raise("usage: mix polianka.import_pi --folder DIR --topic NAME")
    topic = opts[:topic] || Mix.raise("usage: mix polianka.import_pi --folder DIR --topic NAME")
    Mix.Task.run("compile")
    Application.ensure_all_started([:logger])
    home = opts[:home] || Polianka.Paths.root_home(folder, topic)
    File.mkdir_p!(home)

    case Polianka.Pi.Switch.prepare_jcode_root(home, Path.expand(folder), topic) do
      {:ok, %{seeded: nil, imported: 0}} ->
        Mix.shell().info("nothing to import for #{topic} in #{folder} (home #{home})")

      {:ok, %{seeded: n, imported: i}} ->
        Mix.shell().info("imported pi topic #{topic}: seeded #{inspect(n)} messages, #{i} new (home #{home})")
    end
  end
end
