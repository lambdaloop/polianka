defmodule Polianka.Paths do
  @moduledoc """
  Where the node keeps its state on disk, and default locations that depend on the machine. `bin/polianka-paths.sh`
  holds the same topics dir rule for the launchers (`test/polianka/paths_test.exs` compares the two).

  Topics dir, used when `POLIANKA_TOPICS_DIR` is unset: `<fast disk>/polianka-data/topics` when the fast local disk
  (`POLIANKA_FAST_DISK`, default `/nvme1/$USER`, `$USER` falling back to `$LOGNAME`) is a directory, else
  `${XDG_DATA_HOME:-~/.local/share}/polianka/topics`. Existence, not writability, decides: sandboxed sessions see the
  disk read-only and must still resolve the same topics dir as the node.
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

  @doc """
  The live hub's data dir, which sandboxes keep read-only and the broker protects: `POLIANKA_DATA` on the hub, else
  `POLIANKA_HUB_DATA` (a topic node gets it from `node.env`), else on a topic node the parent of its topics dir (the
  default layout `<hub data>/topics`, so a node without the value still protects it), else the node's `data_dir`.
  """
  @spec live_data_dir(%{optional(String.t()) => String.t()}, [String.t()], String.t() | nil) :: String.t()
  def live_data_dir(env \\ System.get_env(), roles \\ Polianka.Config.get(:roles) || [], topics_dir \\ nil) do
    present(env["POLIANKA_DATA"]) || present(env["POLIANKA_HUB_DATA"]) || topic_parent(roles, topics_dir) ||
      Polianka.Config.get(:data_dir)
  end

  @doc "The install config file: `<live hub data dir>/config.toml` (see `live_data_dir/3`), a layer of `Polianka.Config`."
  @spec install_config_file(%{optional(String.t()) => String.t()}) :: String.t()
  def install_config_file(env \\ System.get_env()), do: Path.join(live_data_dir(env), "config.toml")

  defp topic_parent(roles, topics_dir) do
    if "topic" in roles, do: Path.dirname(topics_dir || Polianka.TopicNode.Boot.config()[:topics_dir])
  end

  defp fast_or_xdg(env) do
    fast =
      present(env["POLIANKA_FAST_DISK"]) ||
        Path.join("/nvme1", present(env["USER"]) || present(env["LOGNAME"]) || "polianka")

    if File.dir?(fast),
      do: Path.join(fast, "polianka-data/topics"),
      else: Path.join(xdg_data_home(env), "polianka/topics")
  end

  defp xdg_data_home(env),
    do: present(env["XDG_DATA_HOME"]) || Path.join(present(env["HOME"]) || System.user_home!(), ".local/share")

  defp present(v) when is_binary(v) and v != "", do: v
  defp present(_), do: nil
end
