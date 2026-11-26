defmodule Polianka.EdgeLink.Adapter do
  @moduledoc """
  The public contract of `Polianka.EdgeLink.Client` as the edge runtime and sessions use it.
  `client` is the link process (pid or registered name). The runtime takes the module from its
  `:link_mod` option, so a test can pass `Polianka.EdgeLinkMock` (Mox).
  """

  @type client :: GenServer.server()

  @doc "Publish an event and wait for its stored acknowledgement."
  @callback publish(client(), sid :: String.t(), topic :: String.t(), event :: map()) ::
              {:ok, term()} | {:error, term()}

  @doc "Publish an event that survives a restart of the link."
  @callback publish_durable(client(), sid :: String.t(), topic :: String.t(), event :: map()) ::
              {:ok, term()} | {:error, term()}

  @doc "Publish without waiting."
  @callback publish_nowait(client(), sid :: String.t(), topic :: String.t(), event :: map()) :: :ok | term()

  @doc "Link status map."
  @callback status(client()) :: map()

  @doc "The core policy the link last received."
  @callback policy(client()) :: term()

  @doc "Upload blob bytes; returns the blob reference."
  @callback put_blob(client(), bytes :: binary()) :: term()

  @doc "Flush unsent events."
  @callback flush(client()) :: :ok | term()

  @doc "Ask the core a fresh check."
  @callback fresh_check(client(), class :: term(), args :: term(), timeout()) :: term()

  @doc "Run a tool request on the core."
  @callback tool_req(client(), frame :: map(), timeout()) :: term()

  @doc "Queue a tool request while the link is down."
  @callback queue_tool(client(), frame :: map()) :: term()
end
