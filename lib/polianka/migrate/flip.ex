defmodule Polianka.Migrate.Flip do
  @moduledoc """
  Window phase 6: every topic's owner becomes its topic node, in ONE catalog transaction together with the window
  row (`flipped`). If that write fails nothing changed. Only after it succeeded the live node marks each topic
  `:moved` (it is now a replica: writes and starts refuse) and the machine registry (`index.json`) learns where the
  topics live, so a failed flip leaves no registry behind.
  """
  alias Polianka.Topic.Owner
  alias Polianka.TopicLink.Catalog
  alias Polianka.TopicNode.Registry

  @doc "This machine's name as `bin/polianka-node` checks it (POLIANKA_NODE_HOST, else the host name)."
  def host do
    System.get_env("POLIANKA_NODE_HOST") ||
      case :inet.gethostname() do
        {:ok, name} -> List.to_string(name)
        _ -> "localhost"
      end
  end

  def run(o, topics) do
    host = o[:host] || host()
    meta = Map.new(topics, &{&1, o.live.topic_meta(&1)})
    rows = Map.new(meta, fn {t, m} -> {t, Catalog.moved_row(host, o.epoch, m["slug"], m["cwd"])} end)
    window = (Catalog.window_get(o.store) || %{}) |> Map.put("state", "flipped") |> Map.put("epoch", o.epoch)

    with :ok <- Catalog.put_many(o.store, rows, window) do
      Enum.each(topics, &Owner.mark(&1, :moved))

      Enum.find_value(meta, :ok, fn {t, m} ->
        case Registry.put(o.topics_dir, t, %{"slug" => m["slug"], "home" => host, "cwd" => m["cwd"]}) do
          :ok -> nil
          {:error, e} -> {:error, {:registry, t, e}}
        end
      end)
    end
  end
end
