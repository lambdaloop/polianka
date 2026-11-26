defmodule Polianka.Paths do
  @moduledoc "Where the node keeps its state on disk."

  @doc "The state dir: `POLIANKA_STATE_DIR`, else `~/.local/state/polianka`."
  def state_dir(env \\ System.get_env()) do
    case env["POLIANKA_STATE_DIR"] do
      d when is_binary(d) and d != "" -> d
      _ -> Path.join(System.user_home!(), ".local/state/polianka")
    end
  end

  @doc "A topic root's jcode home for a folder and slug: `<state>/jcode/<sha256(folder \\0 slug)[0,16]>`."
  def root_home(folder, slug, state \\ state_dir()) do
    h =
      :crypto.hash(:sha256, [Polianka.GitLock.realpath(folder), 0, slug])
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    Path.join([state, "jcode", h])
  end
end
