defmodule Polianka.TopicNode.OpenApi do
  @moduledoc """
  The backend `Polianka.CLI.Open` runs against inside a topic node (the cli.sock `open` verb): the node's own runtime,
  which holds only this topic's sessions. A node never creates a topic and never asks the hub who owns one.
  """
  defdelegate sessions(), to: Polianka.CLI.Open
  defdelegate handle(cmd), to: Polianka.CLI.Open
  defdelegate info(sid), to: Polianka.CLI.Open

  def create(_name, _kw),
    do: {:error, "this topic node holds no topic of that name: create topics with pjcode on the live node"}

  def topic_name(_), do: nil
  def moved(_slug, _cwd), do: :none
end
