defmodule Polianka.Edge.Commands.Message do
  @moduledoc "Pure part of the `rpc`/`send` family (step 10): which rpc a command carries and who stopped an abort."
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  alias Polianka.Edge.Commands.Message
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime.Models
  alias Polianka.Edge.Runtime.Sessions

  @doc "`{rpc, cmd_id}` of a message command; a human abort carries who stopped the turn (`now_ms` injected)."
  @spec normalize(map, integer) :: {map, term}
  def normalize(c, now_ms) do
    r = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || c
    cid = c["cmd_id"] || c["id"]

    if is_map(r) and r["type"] == "abort" and r["send_now"] != true and c["actor"] in [nil, "human", "lili"] do
      by = %{"by" => "lili", "via" => c["via"], "at" => now_ms, "cmd" => cid}
      {Map.put(r, "stopped_by", by |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new()), cid}
    else
      {r, cid}
    end
  end

  @doc "Every op this family owns."
  @spec ops() :: [String.t()]
  def ops, do: ["rpc", "send"]

  @doc "Apply the command (its `op` is one of `ops/0`) to the runtime state: `{reply, state}`."
  @spec apply(map, map) :: {map, map}
  def apply(%{"op" => op} = c, st) when op in ["rpc", "send"], do: do_rpc(op, c, st)

  defp do_rpc(op, c, st) when op in ["rpc", "send"] do
    {r, cid} = Message.normalize(c, System.os_time(:millisecond))

    cond do
      is_map(r) and r["type"] in ["set_model", "set_thinking_level"] ->
        Models.record_choice(st, c, r, &Sessions.send_live(&1, &2, c, cid))

      turn_message?(r) and is_map(row(st, sid(c))) and not Polianka.Edge.Runtime.Lease.attached?(st) ->
        refuse(st, c)

      Sessions.message_starts?(st, sid(c), r, c) ->
        Sessions.start_for_message(st, sid(c), r, c, cid)

      Sessions.starting_hold?(row(st, sid(c)), r) ->
        Sessions.hold_starting(st, r, c, cid)

      true ->
        Sessions.send_live(st, r, c, cid)
    end
  end

  # a message that starts or wakes a turn (a prompt, follow-up or steer with text): refused while the topic is not attached
  defp turn_message?(r),
    do: is_map(r) and r["type"] in ["prompt", "follow_up", "steer", nil] and is_binary(r["message"])

  # a message that would start a stopped session, while the topic's jcode is not attached: it waits (the
  # session is never started by it) and goes out on attach (replay_refused/1); the sender sees why
  defp refuse(st, c) do
    reply =
      ok(%{
        "session" => sid(c),
        "queued" => true,
        "reason" => "topic_not_running",
        "detail" => Polianka.Edge.Runtime.Lease.not_running()
      })

    {reply, Map.put(st, :refused, [c | Map.get(st, :refused, [])])}
  end

  @doc "Deliver the messages refused while the topic's jcode was not attached, in arrival order (on attach)."
  @spec replay_refused(map) :: map
  def replay_refused(st) do
    cmds = Enum.reverse(Map.get(st, :refused, []))
    Enum.reduce(cmds, Map.put(st, :refused, []), fn c, acc -> elem(__MODULE__.apply(c, acc), 1) end)
  end
end
