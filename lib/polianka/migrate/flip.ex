defmodule Polianka.Migrate.Flip do
  @moduledoc """
  The name of this machine as the topic-node link knows it (`host/0`). The window phase that flipped every topic's
  owner to its node is gone with the migration window.
  """

  @doc "This machine's name as `bin/polianka-node` checks it (POLIANKA_NODE_HOST, else the host name)."
  def host do
    System.get_env("POLIANKA_NODE_HOST") ||
      case :inet.gethostname() do
        {:ok, name} -> List.to_string(name)
        _ -> "localhost"
      end
  end
end
