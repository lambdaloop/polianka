defmodule PoliankaWeb.Assets do
  @moduledoc """
  Versioned URLs for the files in priv/static and the asset fast path.

  `url/1` gives `/static/<name>?vsn=<hash>` (Plug.Static caches requests with `vsn` for a year), the hash is the
  file's content and is remembered per node. `changed/1` forgets the hashes of the files that changed and tells every
  open LiveView page over the "assets" PubSub topic: the page swaps changed stylesheets in place and offers a reload
  for changed scripts (it never reloads on its own, a half-typed message would be lost).
  scripts/hot-reload.sh calls `changed/1` over rpc after it copied asset-only changes into the running release.
  `on_mount` makes a LiveView page listen.
  """
  import Phoenix.LiveView, only: [connected?: 1, attach_hook: 4, push_event: 3]

  @topic "assets"

  def url(name), do: "/static/#{name}?vsn=#{vsn(name)}"

  @doc "Content hash (8 hex chars) of priv/static/<name>, \"0\" when the file does not exist."
  def vsn(name) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      nil ->
        v =
          case File.read(Path.join(static_dir(), name)) do
            {:ok, bin} -> :crypto.hash(:md5, bin) |> Base.encode16(case: :lower) |> binary_part(0, 8)
            _ -> "0"
          end

        :persistent_term.put({__MODULE__, name}, v)
        v

      v ->
        v
    end
  end

  @doc "Static files that are looked at by name (every file under priv/static, relative path)."
  def names do
    dir = static_dir()

    dir
    |> Path.join("**")
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, dir))
    |> Enum.sort()
  end

  @doc "Forget the hashes of `names` (`:all` = every file) and tell the open pages. Returns the new urls."
  def changed(names) do
    names = if names == :all, do: names(), else: names
    Enum.each(names, &:persistent_term.erase({__MODULE__, &1}))
    files = Enum.map(names, &%{"name" => &1, "url" => url(&1)})
    if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.broadcast(Polianka.PubSub, @topic, {:assets_changed, files})
    files
  end

  def static_dir, do: Application.app_dir(:polianka, "priv/static")

  def on_mount(:default, _params, _session, socket) do
    if connected?(socket), do: Polianka.PubSubSafe.subscribe(@topic)
    {:cont, attach_hook(socket, :assets_changed, :handle_info, &handle/2)}
  end

  @doc false
  def handle({:assets_changed, files}, socket), do: {:halt, push_event(socket, "assets_changed", %{files: files})}
  def handle(_, socket), do: {:cont, socket}
end
