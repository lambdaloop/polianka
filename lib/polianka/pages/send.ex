defmodule Polianka.Pages.Send do
  @moduledoc """
  The session page's send as a record (lane L hook for lane D1's `Polianka.Records.Message`).

  Used only on a topic's home with the `message` switch `new` for that topic, and only for a session of that
  topic (`on?/2`); everywhere else (the hub, old and shadow modes) `PoliankaWeb.Components.Data.act(:send, ..)`
  keeps the old command path unchanged. The record carries the same command frame the old path sends
  (`PoliankaWeb.Actions.Sessions.send/3`), so the runner delivers what the old path would have. No process is
  called to decide: the switch and the session row are store and ETS reads.
  """
  alias Polianka.Machine.Pages, as: MachinePages
  alias Polianka.Records.Switch
  alias PoliankaWeb.Read.Home

  @writer "lili"

  @doc "The records module used (`config :polianka, :page_message_mod`, for tests)."
  def message_mod, do: Polianka.Config.get(:page_message_mod)

  @doc "True when a send to `nid` goes through a `message` record."
  @spec on?(String.t(), keyword) :: boolean
  def on?(nid, opts \\ []) do
    case machine(nid, opts) do
      nil -> on_home?(nid, opts)
      tid -> MachinePages.call(tid, {:send_on, nid, opts}) == {:ok, true}
    end
  end

  # On a machine's pages endpoint (lane L2) no topic node runs here: the decision and the send run in the
  # session's homed topic's node (over its cli.sock), which writes the record; this BEAM opens no topic.db.
  defp machine(nid, opts) do
    if not Keyword.has_key?(opts, :topic) and MachinePages.running?() and Home.topic() == nil,
      do: MachinePages.topic_of(nid)
  end

  defp on_home?(nid, opts) do
    mod = message_mod()

    with tid when is_binary(tid) <- Keyword.get(opts, :topic, Home.topic()),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :send, 5),
         true <- Switch.new?(Keyword.get(opts, :store, Home.store()), "message", tid),
         {:ok, _} <- Home.node(nid, topic: tid) do
      true
    else
      _ -> false
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:send_on_home, kind, reason, false)
  end

  @doc """
  Send `text` to `nid` as a `message` record. Same arguments and results as the old send: `{:ok, id}` (the
  record id, which the bubble then follows), `{:error, {:bad_arg, "empty message"}}`, `{:error, why}`.
  """
  def send(nid, text, opts \\ []) when is_binary(text) do
    case machine(nid, opts) do
      nil -> send_home(nid, text, opts)
      tid -> unwrap(MachinePages.call(tid, {:send, nid, text, opts}))
    end
  end

  defp send_home(nid, text, opts) do
    tid = Keyword.get(opts, :topic, Home.topic())
    store = Keyword.get(opts, :store, Home.store())
    mod = message_mod()

    with {:ok, s} <- Home.node(nid, topic: tid),
         {:ok, frame} <- frame(s, nid, text, opts) do
      id = opts[:idem_key] || "web-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
      data = frame |> mod.data_of_command() |> Map.put("effect_key", id)

      case mod.send(store, @writer, tid, id, data) do
        {:ok, _} -> {:ok, id}
        {:error, _} = e -> e
      end
    end
  end

  defp unwrap({:ok, res}), do: res
  defp unwrap(err), do: err

  @doc false
  # the old path's command frame (PoliankaWeb.Actions.Sessions.send/3 + Cmd.cmd/5)
  def frame(s, nid, text, opts) do
    cond do
      String.trim(text) == "" ->
        {:error, {:bad_arg, "empty message"}}

      s["status"] == "complete" ->
        {:ok, command(nid, "reopen_session", %{"node" => nid, "text" => text}, opts)}

      true ->
        type =
          case Keyword.get(opts, :mode, :send) do
            :send -> "prompt"
            :steer -> "steer"
            :follow_up -> "follow_up"
          end

        rpc = %{"type" => type, "message" => text}
        rpc = if type == "prompt", do: Map.put(rpc, "streamingBehavior", "steer"), else: rpc
        {:ok, command(nid, "rpc", %{"rpc" => rpc}, opts)}
    end
  end

  defp command(nid, op, args, opts) do
    %{
      "op" => op,
      "args" => args,
      "node" => nid,
      "actor" => opts[:actor] || "human",
      "via" => "web",
      "idem_key" => opts[:idem_key]
    }
  end
end
