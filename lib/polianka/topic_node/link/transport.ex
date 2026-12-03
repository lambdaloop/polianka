defmodule Polianka.TopicNode.Link.Transport do
  @moduledoc """
  The wire under `Polianka.TopicNode.Link`. A transport connects, sends text frames and closes. Incoming text
  frames and the end of the connection reach the owner process as messages:

      {:link_frame, conn, text}
      {:link_closed, conn, reason}

  `conn` is whatever `connect/2` returned, so a message from a connection already replaced is told apart.
  The default is `Transport.Ws` (the hub's `/ws/topic`); tests use `Transport.Fake`.
  """

  @type conn :: term

  @callback connect(opts :: keyword, owner :: pid) :: {:ok, conn} | {:error, term}
  @callback send_frame(conn, text :: binary) :: :ok | {:error, term}
  @callback close(conn) :: :ok
end
