defmodule Polianka.Edge.CommandsRegistryTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Commands
  alias Polianka.Edge.Router

  @fams %{
    Polianka.Edge.Commands.Message => ~w(rpc send),
    Polianka.Edge.Commands.Model => ~w(set_model set_thinking_level),
    Polianka.Edge.Commands.Asks => ~w(answer_ask broker_answer),
    Polianka.Edge.Commands.Access => ~w(set_access set_settings auto_add grant write_files topic_settings),
    Polianka.Edge.Commands.Review => ~w(request_review review_result),
    Polianka.Edge.Commands.Autonomy => ~w(pause_all set_autonomy set_mode),
    Polianka.Edge.Commands.Docs =>
      ~w(edit_doc doc_get revert_commit watch_ctl intent_resolve transcript_pull subagent_pull studio_undo ledger presence presence_ping),
    Polianka.Edge.Commands.Lifecycle =>
      ~w(spawn complete_session kill resume pause close_topic topic_attach topic_watches reopen_session handoff handoff_note release delegate relaunch_root relaunch_stale)
  }

  test "every op belongs to exactly one family" do
    all = Commands.all_ops()
    assert all == Enum.uniq(all)
    for op <- all, do: assert(Commands.family(op).ops() |> Enum.member?(op))
  end

  test "rpc and send run in the message family" do
    assert Commands.family("rpc") == Polianka.Edge.Commands.Message
    assert Commands.family("send") == Polianka.Edge.Commands.Message
    assert Commands.family("no_such_op") == nil
  end

  test "a family answers apply(cmd, state) for every op it lists, and has no run/3" do
    for {mod, ops} <- @fams do
      Code.ensure_loaded!(mod)
      assert function_exported?(mod, :apply, 2), "#{inspect(mod)}.apply/2"
      refute function_exported?(mod, :run, 3), "#{inspect(mod)}.run/3 is gone"
      for op <- ops, do: assert(Commands.family(op) == mod)
    end
  end

  test "an unknown op is refused and the state is unchanged" do
    assert {%{"accepted" => false, "error" => "unknown op" <> _}, :st} = Commands.run("no_such_op", %{}, :st)
  end

  test "each family owns the ops it lists" do
    for {mod, ops} <- @fams, op <- ops, do: assert(Commands.family(op) == mod, "#{op} in #{inspect(mod)}")
    assert Enum.sort(Commands.all_ops()) == Enum.sort(Enum.flat_map(@fams, fn {_, ops} -> ops end))
  end

  test "the router names the family of an op from the registry" do
    assert Router.family("rpc") == :message
    assert Router.family(%{"op" => "pause_all"}) == :autonomy
    assert Router.family("no_such_op") == :unknown
  end
end
