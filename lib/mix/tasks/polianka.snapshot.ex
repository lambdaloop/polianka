defmodule Mix.Tasks.Polianka.Snapshot do
  @shortdoc "Consistent copy of the running node's core.db (online, via the node)"
  @moduledoc """
  Takes a consistent, verified copy of the live event store through the running
  node, never opening core.db from outside (an outside reader can block the hub's
  writer: never run `sqlite3 core.db` on a live store).

      mix polianka.snapshot DEST [--node NAME] [--cookie-file FILE] [--timeout SEC]

  The node runs `Polianka.EventStore.snapshot/3`: `VACUUM INTO` on a read connection
  beside the writer (the writer keeps committing), then fsync, `quick_check`, and an
  atomic rename to DEST. DEST must not exist. Defaults: node `polianka@127.0.0.1`,
  cookie from `$POLIANKA_DATA/cookie`, timeout 600 s. Prints the result as JSON.

  `--local` runs in this VM instead (tests, or a node started with `iex -S mix`).
  """
  use Mix.Task

  @switches [node: :string, cookie_file: :string, timeout: :integer, local: :boolean]

  @impl true
  def run(argv) do
    {opts, args, _} = OptionParser.parse(argv, strict: @switches)

    dest =
      case args do
        [d] -> Path.expand(d)
        _ -> Mix.raise("usage: mix polianka.snapshot DEST [--node NAME] [--cookie-file FILE] [--timeout SEC]")
      end

    ms = (opts[:timeout] || 600) * 1000

    res =
      if opts[:local] do
        Polianka.EventStore.snapshot(Polianka.EventStore, dest, ms)
      else
        remote(opts, dest, ms)
      end

    case res do
      {:ok, info} ->
        Mix.shell().info(JSON.encode!(info))
        info

      {:error, e} ->
        Mix.raise("snapshot failed: #{inspect(e)}")
    end
  end

  defp remote(opts, dest, ms) do
    node = String.to_atom(opts[:node] || "polianka@127.0.0.1")
    cookie_file = opts[:cookie_file] || Path.join(System.get_env("POLIANKA_DATA") || ".", "cookie")

    unless Node.alive?() do
      {:ok, _} = Node.start(:"snapshot-#{System.unique_integer([:positive])}@127.0.0.1", :longnames)
    end

    case File.read(cookie_file) do
      {:ok, c} -> Node.set_cookie(node, String.to_atom(String.trim(c)))
      _ -> :ok
    end

    try do
      :erpc.call(node, Polianka.EventStore, :snapshot, [Polianka.EventStore, dest, ms], ms + 10_000)
    catch
      kind, why -> {:error, {kind, why}}
    end
  end
end
