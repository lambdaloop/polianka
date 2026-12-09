defmodule Polianka.TopicNode.ReleaseStatus do
  @moduledoc """
  Which release each topic node runs and whether a hot reload is still waiting for it (the `topic_nodes` key of
  `/health`).

  Per node it reads `<topics_dir>/<id>/release` (the release the node pinned on its last hot load or follow) and
  `<topics_dir>/<id>/follow.json` (written by `scripts/node-hot-load.sh` when a reload needs a restart, and kept until
  `scripts/node-follow.sh` has moved the node). The hub's release is what `var/releases/current` points at. Nothing
  here contacts a node: an unreadable file reads as unknown, so `/health` never waits on a node.
  """

  @failed ~w(rolled_back stop_failed node_down retrying)

  @doc "`%{current: short sha | nil, nodes: [%{topic, release, state, to, reason, since}]}`, one row per node dir."
  def report(topics_dir \\ Polianka.Machine.Pages.topics_dir(), current_dir \\ current_dir()) do
    current = short(current_dir)
    %{current: current, nodes: for(id <- node_ids(topics_dir), do: node(topics_dir, id, current))}
  end

  @doc "One warning per node whose follow to the hub release failed: it stays on its old release until fixed."
  def warnings(%{nodes: nodes}) do
    for %{state: state} = n <- nodes,
        state in @failed,
        do: %{
          topic: n.topic,
          warning: "topic node #{n.topic} stayed on #{n.release}: follow to #{n.to} #{state}: #{n.reason}"
        }
  end

  @doc "The release `var/releases/current` points at under the hub root (`POLIANKA_ROOT`, else the working dir), or nil."
  def current_dir do
    link = Path.join(System.get_env("POLIANKA_ROOT") || File.cwd!(), "var/releases/current")

    case File.read_link(link) do
      {:ok, target} -> Path.expand(target, Path.dirname(link))
      _ -> nil
    end
  end

  defp node(dir, id, current) do
    release = short(read(Path.join([dir, id, "release"])))

    case follow(Path.join([dir, id, "follow.json"])) do
      nil ->
        %{topic: id, release: release, state: plain_state(release, current), to: nil, reason: nil, since: nil}

      f ->
        %{
          topic: id,
          release: release,
          state: f["state"],
          to: short(f["to"]),
          reason: f["reason"],
          since: f["since"]
        }
    end
  end

  defp plain_state(nil, _current), do: "unknown"
  defp plain_state(release, release), do: "current"
  defp plain_state(_release, _current), do: "behind"

  defp node_ids(dir) when is_binary(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            File.exists?(Path.join([dir, name, "release"])) or File.exists?(Path.join([dir, name, "follow.json"])),
            do: name

      _ ->
        []
    end
  end

  defp node_ids(_dir), do: []

  defp follow(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{} = f} <- JSON.decode(text) do
      f
    else
      _ -> nil
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, text} -> String.trim(text)
      _ -> nil
    end
  end

  defp short(dir) when is_binary(dir) and dir != "" do
    case File.read(Path.join(dir, ".commit")) do
      {:ok, sha} -> String.slice(String.trim(sha), 0, 8)
      _ -> dir |> Path.basename() |> String.slice(0, 8)
    end
  end

  defp short(_dir), do: nil
end
