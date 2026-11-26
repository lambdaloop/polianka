defmodule Polianka.Harness.Jcode.Hello do
  @moduledoc """
  Pure helpers for the Harness API v2 hello: which caps Polianka asks for, the hello frame fields that
  go with them, and what a `hello_ok` granted. With `v2: false` (flag `:harness_v2` off) nothing is added,
  so the hello is byte-identical to the one sent before v2 existed.
  """

  @wanted ~w(ready lifetime idempotent_create msg_ids tool_timeouts call_ids_v2 wake_ack event_seq)

  @doc "Caps asked for in `caps_wanted`."
  def wanted, do: @wanted

  @doc "Extra hello fields for a v2 hello (`%{}` when v2 is off)."
  @spec fields(boolean, pos_integer) :: map
  def fields(false, _grace_ms), do: %{}
  def fields(true, grace_ms),
    do: %{caps_wanted: @wanted, lifetime: %{on_disconnect: "continue", owner_grace_ms: grace_ms}}

  @doc "Caps a `hello_ok` granted (`[]` from an old daemon, which ignores `caps_wanted`)."
  @spec granted(map) :: [String.t()]
  def granted(%{"granted" => g}) when is_list(g), do: Enum.filter(g, &(&1 in @wanted))
  def granted(_), do: []

  @doc """
  `{reattach, lifetime}` for a hello_ok: with a granted `lifetime` the owner token needs only
  `session_tool_reattach`, and no second mobile-name hello is needed; otherwise both legacy caps.
  """
  @spec reattach(map, [String.t()]) :: {boolean, boolean}
  def reattach(ok, legacy_caps) do
    caps = ok["capabilities"] || []
    lifetime = "lifetime" in granted(ok)
    {if(lifetime, do: "session_tool_reattach" in caps, else: Enum.all?(legacy_caps, &(&1 in caps))), lifetime}
  end

  @doc "Delivery branch for a connection: `:v2` when the daemon grants `msg_ids`, else `:legacy`."
  @spec branch([String.t()]) :: :v2 | :legacy
  def branch(granted), do: if("msg_ids" in granted, do: :v2, else: :legacy)
end
