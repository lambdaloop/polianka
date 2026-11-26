defmodule Polianka.Edge.Runtime.LaunchHome do
  @moduledoc """
  Child home files for the edge runtime's launch: the short run dir, the login/config seeding from the
  manager's home and the move of a child's shared state file and jcode session files into its own home.
  Split out of Launch, which delegates the public entry points.
  """
  alias Polianka.Fs
  alias Polianka.Harness.H
  alias Polianka.Persist
  alias Polianka.Persist.Raw

  @doc false
  def short_run(home), do: H.home_layout(home)

  @doc false
  def seed_home(from, to), do: H.seed_home(from, to)

  @doc false
  def move_shared_state(from, to, id) do
    old = Path.join(from, "polianka-session.#{id}.json")
    new = Path.join(to, "polianka-session.#{id}.json")

    with true <- Persist.get(:session_state, new) == %{},
         %{"jsid" => jsid} when is_binary(jsid) <- Persist.get(:session_state, old) do
      Fs.mkdir_p!(Path.join(to, "sessions"))

      for f <- Path.wildcard(Path.join([from, "sessions", jsid <> "*"])),
          do: Raw.copy(:env, f, Path.join([to, "sessions", Path.basename(f)]))

      Persist.move(:session_state, old, new)
    end

    :ok
  end
end
