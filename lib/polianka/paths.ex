defmodule Polianka.Paths do
  @moduledoc """
  Where the node keeps its state on disk, and default locations that depend on the machine. `bin/polianka-paths.sh`
  holds the same topics dir rule for the launchers (`test/polianka/paths_test.exs` compares the two).

  Topics dir, used when `POLIANKA_TOPICS_DIR` is unset: `<fast disk>/polianka-data/topics` when the fast local disk
  (`POLIANKA_FAST_DISK`, default `/nvme1/$USER`, `$USER` falling back to `$LOGNAME`) is a writable directory, else
  `${XDG_DATA_HOME:-~/.local/share}/polianka/topics`.
  """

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

  @doc "The topics dir: `POLIANKA_TOPICS_DIR`, else the default rule above. `env` is the environment to read."
  @spec default_topics_dir(%{optional(String.t()) => String.t()}) :: String.t()
  def default_topics_dir(env \\ System.get_env()) do
    case present(env["POLIANKA_TOPICS_DIR"]) do
      nil -> fast_or_xdg(env)
      dir -> dir
    end
  end

  defp fast_or_xdg(env) do
    fast =
      present(env["POLIANKA_FAST_DISK"]) ||
        Path.join("/nvme1", present(env["USER"]) || present(env["LOGNAME"]) || "polianka")

    if writable_dir?(fast),
      do: Path.join(fast, "polianka-data/topics"),
      else: Path.join(xdg_data_home(env), "polianka/topics")
  end

  defp xdg_data_home(env),
    do: present(env["XDG_DATA_HOME"]) || Path.join(present(env["HOME"]) || System.user_home!(), ".local/share")

  defp writable_dir?(dir) do
    match?({:ok, %File.Stat{type: :directory, access: a}} when a in [:read_write, :write], File.stat(dir))
  end

  defp present(v) when is_binary(v) and v != "", do: v
  defp present(_), do: nil
end
