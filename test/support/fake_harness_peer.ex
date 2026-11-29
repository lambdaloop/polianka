defmodule Polianka.Test.FakeHarnessPeer do
  @moduledoc """
  Scripted JSONL peer on a unix socket standing in for a jcode daemon. `mode`: `:legacy` (ignores caps_wanted)
  or `:v2` (grants every cap asked for and sends `ready`). Every request it receives is sent to the test
  process as `{:peer_got, mode, frame}`; hellos are numbered so tests can count reconnects.
  """

  def start(mode, test_pid, opts \\ []) do
    {:ok, seen} =
      Agent.start(fn ->
        %{inject: Keyword.get(opts, :inject, true), ids: MapSet.new(), big_early: Keyword.get(opts, :big_early, false)}
      end)

    start_seen(mode, test_pid, seen)
  end

  @doc "Switch whether the peer follows `message_accepted` with `message_injected` (a daemon that dies before injecting)."
  def inject(path_tuple, on?), do: Agent.update(elem(path_tuple, 3), &%{&1 | inject: on?})

  defp start_seen(mode, test_pid, seen) do
    path = Path.join(System.tmp_dir!(), "fhp-#{System.unique_integer([:positive])}.sock")
    File.rm(path)
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}, packet: :raw])
    pid = spawn_link(fn -> accept(l, {mode, seen}, test_pid) end)
    {path, pid, l, seen}
  end

  def stop({path, pid, l, seen}) do
    if Process.alive?(seen), do: Agent.stop(seen)
    Process.unlink(pid)
    Process.exit(pid, :kill)
    :gen_tcp.close(l)
    File.rm(path)
  end

  defp accept(l, mode, t) do
    case :gen_tcp.accept(l) do
      {:ok, s} ->
        pid =
          spawn(fn ->
            receive do
              :go -> serve(s, mode, t, "")
            end
          end)

        :gen_tcp.controlling_process(s, pid)
        send(pid, :go)
        accept(l, mode, t)

      _ ->
        :ok
    end
  end

  defp serve(s, mode, t, buf) do
    case :gen_tcp.recv(s, 0, 5_000) do
      {:ok, d} -> serve_lines(s, mode, t, buf <> d)
      _ -> :ok
    end
  end

  defp serve_lines(s, mode, t, buf) do
    case String.split(buf, "\n", parts: 2) do
      [line, rest] ->
        f = JSON.decode!(line)
        {m, seen} = mode
        send(t, {:peer_got, m, f})
        big_early(s, seen, f)
        reply(s, m, f)
        deliver(s, m, seen, f)
        serve_lines(s, mode, t, rest)

      _ ->
        serve(s, mode, t, buf)
    end
  end

  # a v2 daemon dedupes by client_msg_id: first sight -> accepted + injected, repeat -> accepted duplicate only
  defp deliver(s, :v2, seen, %{"req" => r, "client_msg_id" => c, "id" => _})
       when r in ["send_message", "soft_interrupt"] do
    {dup, inj} =
      Agent.get_and_update(seen, fn st ->
        {{MapSet.member?(st.ids, c), st.inject}, %{st | ids: MapSet.put(st.ids, c)}}
      end)

    send_frame(s, %{"ev" => "message_accepted", "client_msg_id" => c, "disposition" => "queued", "duplicate" => dup})
    if inj and not dup, do: send_frame(s, %{"ev" => "message_injected", "client_msg_id" => c, "turn_id" => 1})
  end

  defp deliver(_, _, _, _), do: :ok

  # `big_early: true`: an event over 16 MiB (replayed history) arrives before the hello reply
  defp big_early(s, seen, %{"req" => "hello"}) do
    if Agent.get(seen, & &1.big_early) do
      pad = String.duplicate("x", 17 * 1024 * 1024)
      :gen_tcp.send(s, ~s({"ev":"history","blob":"#{pad}"}) <> "\n")
    end
  end

  defp big_early(_, _, _), do: :ok

  defp send_frame(s, m), do: :gen_tcp.send(s, JSON.encode!(m) <> "\n")

  defp reply(s, mode, %{"req" => "hello", "id" => id} = f) do
    # an old daemon: owner-token caps only for the mobile client name (it keeps the turn alive for those)
    caps =
      if mode == :legacy and not String.starts_with?(f["client"], "jcode-ios"),
        do: [],
        else: ["session_tool_reattach", "continue_on_disconnect"]

    ok = %{"ev" => "hello_ok", "reply_to" => id, "version" => 1, "capabilities" => caps, "server" => "fake"}

    if mode == :v2 and is_list(f["caps_wanted"]) do
      send_frame(s, Map.merge(ok, %{"api_minor" => 12, "granted" => f["caps_wanted"]}))
      send_frame(s, %{"ev" => "ready", "daemon_epoch" => "ep1", "sessions" => [], "version" => 1})
    else
      send_frame(s, ok)
    end
  end

  defp reply(s, _, %{"req" => r, "id" => id} = f) when r in ["create_session", "attach_session"],
    do:
      send_frame(s, %{
        "ev" => "attached",
        "reply_to" => id,
        "session" => %{"session_id" => f["session_id"] || "S1", "status" => "idle"}
      })

  defp reply(s, _, %{"req" => "ping", "id" => id}), do: send_frame(s, %{"ev" => "pong", "reply_to" => id})
  defp reply(s, _, %{"id" => id}), do: send_frame(s, %{"ev" => "ok", "reply_to" => id})
  defp reply(_, _, _), do: :ok
end
