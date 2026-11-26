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

  # per-tool wait budgets: a tool that waits on a human gets far longer than a plain lookup
  @human_tools ~w(ask_user jcode_tool_gate contact_parent)
  @default_timeout_ms 300_000
  @human_timeout_ms 3_600_000
  @spawn_timeout_ms 900_000

  @doc "`timeout_ms` the tools table gives a custom tool."
  @spec tool_timeout_ms(String.t()) :: pos_integer
  def tool_timeout_ms(name) when name in @human_tools, do: @human_timeout_ms
  def tool_timeout_ms("hub_spawn"), do: @spawn_timeout_ms
  def tool_timeout_ms(_), do: @default_timeout_ms

  @doc """
  Stamp `timeout_ms` on every custom tool of a ToolConfiguration, only when the daemon granted
  `tool_timeouts` and speaks `harness_v2_tools` (else the field is unknown to it).
  """
  @spec with_timeouts(map, [String.t()], [String.t()]) :: map
  def with_timeouts(%{"custom" => c} = tools, granted, caps) when is_list(c) do
    if "tool_timeouts" in granted and "harness_v2_tools" in caps,
      do: %{tools | "custom" => Enum.map(c, &stamp/1)},
      else: tools
  end
  def with_timeouts(tools, _granted, _caps), do: tools

  defp stamp(%{"name" => n} = t) when is_binary(n), do: Map.put_new(t, "timeout_ms", tool_timeout_ms(n))
  defp stamp(t), do: t

  @doc "The attach_session request; `resume_after` (last seen event seq) only when `event_seq` was granted."
  @spec attach(String.t(), integer | nil, [String.t()]) :: map
  def attach(jsid, seq, granted) do
    base = %{req: "attach_session", session_id: jsid}
    if is_integer(seq) and "event_seq" in granted, do: Map.put(base, :resume_after, seq), else: base
  end

  @doc "Delivery branch for a connection: `:v2` when the daemon grants `msg_ids`, else `:legacy`."
  @spec branch([String.t()]) :: :v2 | :legacy
  def branch(granted), do: if("msg_ids" in granted, do: :v2, else: :legacy)
end
