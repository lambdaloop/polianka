defmodule Polianka.CLI do
  @moduledoc """
  `polianka` (spec §10, replaces `polianka-jcode`). `bin/polianka` is a thin shell wrapper:
  it sends argv to the running edge node (`<release> rpc "Polianka.CLI.rpc(<base64 argv>)"`),
  and acts on the reply, so the TUI process is a plain jcode client and quitting it ends nothing.

      polianka topic [name]          start or resume the topic's manager session, exec jcode on it
      polianka attach <session>      attach jcode to any local session
      polianka attach <session> --host H   remote: ssh socket forward, then jcode
      polianka topic new <name> [--host EDGE]   create a native topic; its manager runs on EDGE
      polianka topics                list topics on this edge
      polianka socket <session>      print the daemon socket path (used by remote attach)

  Reply protocol (stdout of rpc): first line `exec`, `print` or `error`; for `exec` each
  following line is one argv element; otherwise the rest is text.

  The session side is a module (`config :polianka, :cli_sessions`, default
  `Polianka.Sessions`) with `ensure_manager(topic | nil) :: {:ok, %{socket: path}}`,
  `socket_for(session) :: {:ok, path}` and `list_topics() :: [%{id, title, state}]`.
  """

  @doc "Entry from `bin/polianka`; prints the reply."
  def rpc(b64) do
    {argv, cwd} =
      case b64 |> Base.decode64!() |> JSON.decode!() do
        %{"argv" => a} = m -> {a, m["cwd"]}
        a when is_list(a) -> {a, nil}
      end

    IO.write(format(run(argv, nil, cwd)))
  end

  def format({:exec, argv}), do: Enum.join(["exec" | argv], "\n") <> "\n"
  def format({:print, text}), do: "print\n" <> text <> "\n"
  def format({:error, msg}), do: "error\n" <> msg <> "\n"
  def format({:error, msg, code}), do: "error #{code}\n" <> msg <> "\n"

  def run(argv, api \\ nil, cwd \\ nil)

  def run(["hub" | rest], _api, cwd), do: Polianka.CLI.Hub.run(rest, cwd)

  def run(argv, api, _cwd) do
    api = api || Application.get_env(:polianka, :cli_sessions, Polianka.Sessions)
    case argv do
      ["topic", "new" | rest] -> new_topic(api, rest)
      ["topic"] -> manager(api, nil)
      ["topic", name] -> manager(api, name)
      ["attach", sid] -> with {:ok, path} <- safe(fn -> api.socket_for(sid) end), do: {:exec, jcode(path)}
      ["socket", sid] -> with {:ok, path} <- safe(fn -> api.socket_for(sid) end), do: {:print, path}
      ["topics"] -> with {:ok, l} <- safe(fn -> {:ok, api.list_topics()} end), do: {:print, table(l)}
      _ -> {:error, usage()}
    end
  end

  defp manager(api, name) do
    with {:ok, %{socket: path}} <- safe(fn -> api.ensure_manager(name) end), do: {:exec, jcode(path)}
  end

  defp new_topic(api, args) do
    {host, words} = take_host(args, nil, [])

    case Enum.join(words, " ") |> String.trim() do
      "" ->
        {:error, usage()}

      name ->
        host = host || default_edge()

        create =
          if Code.ensure_loaded?(api) and function_exported?(api, :create_topic, 2),
            do: fn -> api.create_topic(name, host: host) end,
            else: fn -> Polianka.Topic.create(name, host: host) end

        with {:ok, %{topic: t, manager: m}} <- safe(create),
             do: {:print, "created topic #{t} on #{host} (manager #{m}); `polianka topic #{t}` to attach"}
    end
  end

  defp take_host(["--host", h | rest], _, acc), do: take_host(rest, h, acc)
  defp take_host([w | rest], h, acc), do: take_host(rest, h, [w | acc])
  defp take_host([], h, acc), do: {h, Enum.reverse(acc)}

  @doc false
  def default_edge do
    (Application.get_env(:polianka, :edge_link) || [])[:edge] || Polianka.Jcode.Daemon.edge_id()
  end

  defp safe(f) do
    case f.() do
      {:ok, _} = ok -> ok
      {:error, e} -> {:error, "polianka: #{fmt(e)}"}
      other -> {:error, "polianka: unexpected #{inspect(other)}"}
    end
  rescue
    UndefinedFunctionError -> {:error, "polianka: the edge has no session service yet"}
    e -> {:error, "polianka: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "polianka: edge busy or down (#{inspect(r)})"}
  end

  defp fmt(e) when is_binary(e), do: e
  defp fmt(e), do: inspect(e)

  def jcode(path), do: [System.get_env("PE_JCODE_BIN") || "jcode", "--socket", path]

  defp table([]), do: "(no topics)"
  defp table(l), do: Enum.map_join(l, "\n", fn t -> "#{t[:id] || t["id"]}\t#{t[:state] || t["state"]}\t#{t[:title] || t["title"]}" end)

  def usage, do: "usage: polianka topic [name] | topic new <name> [--host EDGE] | attach <session> [--host H] | topics | socket <session>"
end
