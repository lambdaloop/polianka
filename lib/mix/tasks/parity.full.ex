defmodule Mix.Tasks.Parity.Full do
  @shortdoc "Replay-parity tests including the big (3000 event) stream"
  @moduledoc "Runs `test/parity` with the `:replay` tag included."
  use Mix.Task

  @impl true
  def run(args), do: Mix.Task.run("test", ["test/parity", "--include", "replay" | args])
end
