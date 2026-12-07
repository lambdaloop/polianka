defmodule Mix.Tasks.Prompts.Eval do
  @shortdoc "Run the c12 prompt eval cases against a model command (not CI)"
  @moduledoc """
  `mix prompts.eval [--cmd CMD] [--case ID] [--dir DIR]`: for each case in `DIR` (default `test/prompts/evals`),
  compose the prompt of the fixture session in the case's record modes and append the wake digest and tool
  results.

  Without `--cmd` it prints each input (a dry run). With `--cmd`, the input is written to a file and `CMD` runs
  through `sh -c` with the file on stdin, e.g. `--cmd "jcode run --no-update -"`; the reply is graded against the
  case's `required` and `forbidden` patterns. Exits non-zero when a case fails. Needs a model, so it is not in CI;
  `test/prompts/eval_cases_test.exs` checks the cases themselves.
  """
  use Mix.Task

  alias Polianka.Root.PromptEvals

  @state "test/root/fixtures/input_compose.json"
  @sid "s_r1"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.config", [])
    {o, _, _} = OptionParser.parse(args, strict: [cmd: :string, case: :string, dir: :string])
    dir = o[:dir] || "test/prompts/evals"
    shipped = Path.join(File.cwd!(), "priv/prompts")
    state = @state |> File.read!() |> JSON.decode!() |> Map.fetch!("compose_cases") |> hd() |> Map.fetch!("state")
    cases = dir |> PromptEvals.load() |> Enum.filter(&(o[:case] in [nil, &1["id"]]))

    fails =
      for c <- cases, r = eval(c, state, shipped, o[:cmd]), r != [] do
        Mix.shell().error("FAIL #{c["id"]}: #{Enum.join(r, "; ")}")
        c["id"]
      end

    Mix.shell().info("#{length(cases) - length(fails)}/#{length(cases)} passed")
    if fails != [], do: exit({:shutdown, 1})
  end

  defp eval(c, state, shipped, nil) do
    Mix.shell().info("=== #{c["id"]}\n" <> input(c, state, shipped))
    []
  end

  defp eval(c, state, shipped, cmd) do
    path = Path.join(System.tmp_dir!(), "prompt_eval_#{c["id"]}.txt")
    File.write!(path, input(c, state, shipped))
    {reply, status} = System.cmd("sh", ["-c", cmd <> " < " <> path], stderr_to_stdout: true, env: [])
    if status == 0, do: PromptEvals.grade(c, reply), else: ["command exited #{status}"]
  end

  defp input(c, state, shipped),
    do: "SYSTEM PROMPT:\n" <> PromptEvals.prompt(c, state, @sid, shipped) <> "\n\nTURN:\n" <> PromptEvals.turn(c)
end
