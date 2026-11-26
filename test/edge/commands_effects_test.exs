defmodule Polianka.Test.RecEffects do
  @moduledoc false
  # records every effect in the process dictionary: the families run inline in the test process
  @behaviour Polianka.Edge.Effects

  def calls, do: :lists.reverse(Process.get(:rec_effects, []))

  defp rec(c), do: ret(c, :ok)

  defp ret(c, value) do
    Process.put(:rec_effects, [c | Process.get(:rec_effects, [])])
    value
  end

  @impl true
  def publish(_st, s, type, payload), do: rec({:publish, s["id"], type, payload})
  @impl true
  def send_message(_st, sid, text), do: rec({:send_message, sid, text})
  @impl true
  def deliver_message(_st, sid, text), do: ret({:deliver_message, sid, text}, :ok)
  @impl true
  def history(_st, sid), do: ret({:history, sid}, {:ok, []})
  @impl true
  def rpc_async(_st, s, req), do: ret({:rpc_async, s["id"], req}, :ok)
  @impl true
  def deliver_rpc(_st, mgr, req, cid, actor), do: ret({:deliver_rpc, mgr["id"], req, cid, actor}, :ok)
  @impl true
  def finalize_when_idle(_st, sid), do: ret({:finalize_when_idle, sid}, :ok)
  @impl true
  def send_when_up(_st, sid, text), do: ret({:send_when_up, sid, text}, :ok)

  @impl true
  def defer(_c, st, job, {m, f, a}, _ms) do
    rec({:defer, job})
    apply(m, f, [st, {:done, :ok} | a])
  end

  @impl true
  def broker_answer(_st, ask, approver, option), do: ret({:broker_answer, ask, approver, option}, :approved)
  @impl true
  def create_grant(_st, attrs, path), do: ret({:create_grant, attrs, path}, "g1")
  @impl true
  def revoke_grant(_st, gid, sid, topic, path), do: rec({:revoke_grant, gid, sid, topic, path})
  @impl true
  def put_view(_st, root, view), do: ret({:put_view, root, view}, :ok)
  @impl true
  def studio_undo(_st, cwd, sid, force?), do: ret({:studio_undo, cwd, sid, force?}, {:error, "not_found", "none"})
  @impl true
  def release(_st, sid, run), do: ret({:release, sid, run}, :ok)
  @impl true
  def procs(_st, run), do: ret({:procs, run}, [])
end

defmodule Polianka.Edge.CommandsEffectsTest do
  # the command families name every outside effect through Polianka.Edge.Effects: with a recording implementation
  # they run with no session, broker, harness, task or disk behind them
  use ExUnit.Case, async: true

  alias Polianka.Edge.Commands
  alias Polianka.Edge.Effects
  alias Polianka.Test.RecEffects

  @families Path.wildcard("lib/polianka/edge/commands/*.ex")
  @callbacks Effects.behaviour_info(:callbacks)

  defp st(extra \\ %{}), do: Map.merge(%{o: %{effects: RecEffects}, stab: nil, roots: %{}}, extra)

  describe "the effect port" do
    test "the Live implementation and the recording one cover every callback" do
      for mod <- [Polianka.Edge.Effects.Live, RecEffects], {f, a} <- @callbacks do
        Code.ensure_loaded!(mod)
        assert function_exported?(mod, f, a), "#{inspect(mod)} lacks #{f}/#{a}"
      end
    end

    test "impl/1 is Live unless the runtime options carry :effects" do
      assert Effects.impl(%{o: %{}}) == Polianka.Edge.Effects.Live
      assert Effects.impl(%{o: %{effects: RecEffects}}) == RecEffects
    end
  end

  describe "families without a process" do
    test "broker_answer asks the broker through the port" do
      c = %{"args" => %{"ask" => "a1", "option" => "yes"}}
      {reply, _} = Commands.run("broker_answer", c, st())
      assert reply["ask"] == "a1"
      assert [{:broker_answer, "a1", "lili", "yes"}] = RecEffects.calls()
    end

    test "grant creates and revokes through the port" do
      create = %{"args" => %{"op" => "create", "d12_class" => "file"}, "topic" => "t1", "node" => "s1"}
      {reply, _} = Commands.run("grant", create, st())
      assert reply["grant"] == "g1"

      {reply, _} =
        Commands.run("grant", %{"args" => %{"op" => "revoke", "policy" => "g9"}, "topic" => "t1", "node" => "s1"}, st())

      assert reply["revoked"] == true

      assert [{:create_grant, %{"class" => "file"}, _}, {:revoke_grant, "g9", "s1", "t1", _}] = RecEffects.calls()
    end

    test "write_files defers its job as data and writes nothing itself" do
      root = Path.join(System.tmp_dir!(), "no_such_root_#{System.unique_integer([:positive])}")
      files = [%{"path" => "a/b.md", "text" => "x"}]
      {reply, _} = Commands.run("write_files", %{"root" => root, "files" => files}, st())

      assert reply["written"] == ["a/b.md"]
      assert [{:defer, {:write_files, ^root, ^files}}] = RecEffects.calls()
      refute File.exists?(root)
    end

    test "presence puts the view on the topic root and publishes presence.changed" do
      c = %{"topic" => "t1", "args" => %{"state" => "away"}}
      {reply, _} = Commands.run("presence", c, st(%{roots: %{"t1" => self()}}))

      me = self()
      assert reply["state"] == "away"

      assert [
               {:put_view, ^me, %{"presence" => %{"forced" => %{"state" => "away"}}}},
               {:publish, nil, "presence.changed", _}
             ] = RecEffects.calls()
    end

    test "set_mode on an unknown session is refused without an effect" do
      {reply, _} = Commands.run("set_mode", %{"node" => "nope", "args" => %{"mode" => "ops"}}, st())
      assert reply["error"] || reply["ok"] == false
      assert RecEffects.calls() == []
    end
  end

  describe "family sources" do
    @banned_modules [:Rpc, :Defer, :BrokerGlue, :H, :Daemon, :Conn, :Task, :File, :Process, :GenServer, :Server, :Turns]
    @banned_runtime [:run, :publish, :mod, :release_fun]

    defp banned?(last, fun),
      do:
        last in @banned_modules or (last == :Runtime and fun in @banned_runtime) or
          (last == :Answers and fun == :deliver)

    defp violations(file) do
      {:ok, ast} = file |> File.read!() |> Code.string_to_quoted()

      {_, found} =
        Macro.prewalk(ast, [], fn
          {{:., _, [{:__aliases__, _, parts}, fun]}, meta, _} = n, acc when is_list(parts) ->
            last = List.last(parts)
            {n, if(banned?(last, fun), do: [{Path.basename(file), meta[:line], "#{last}.#{fun}"} | acc], else: acc)}

          {:send, meta, [_, _]} = n, acc ->
            {n, [{Path.basename(file), meta[:line], "send/2"} | acc]}

          n, acc ->
            {n, acc}
        end)

      found
    end

    test "no family calls a session, the broker, the harness, a task or the disk directly" do
      assert length(@families) == 8
      assert Enum.flat_map(@families, &violations/1) == []
    end

    test "the scan sees a direct call" do
      path = Path.join(System.tmp_dir!(), "bad_family_#{System.unique_integer([:positive])}.ex")
      File.write!(path, "defmodule X do\n  def f(st), do: Polianka.Edge.Runtime.publish(st, %{}, \"t\", %{})\nend\n")
      on_exit(fn -> File.rm(path) end)
      assert [{_, 2, "Runtime.publish"}] = violations(path)
    end
  end
end
