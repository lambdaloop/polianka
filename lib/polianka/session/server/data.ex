defmodule Polianka.Session.Server.Data do
  @moduledoc false
  @enforce_keys [:id]
  defstruct vsn: 6, id: nil, home: nil, run: nil, cwd: nil, jcode_bin: nil, policy: %{}, git: "git",
            client: nil, conn: nil, jsid: nil, info: %{}, task: nil, subs: %{}, accept_q: :queue.new(),
            follow_ups: :queue.new(), pending_tools: nil, ask: nil, text: [], events: 0, turns: 0,
            daemon_fails: 0, why: nil, connect_ms: 120_000, owner_token: nil, topic: nil,
            link: Polianka.EdgeLink.Client, published: 0, dropped: 0, backoff_ms: 0,
            bg: MapSet.new(), swaps: 0, bin_check_ms: 5_000, role: nil, tool_ctx: nil, tool_tasks: %{}, adopted: false,
            sandbox: nil, tool_in: %{}

  @type t :: %__MODULE__{vsn: pos_integer(), id: String.t() | nil, turns: non_neg_integer(), events: non_neg_integer()}
end
