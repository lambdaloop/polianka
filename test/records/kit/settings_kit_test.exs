defmodule Polianka.Records.Kit.SettingsKitTest do
  # c13/c14: the settings reconciler (session_settings, topic_settings) under the shared reconciler kit, on a real
  # topic edge (`Polianka.Edge.Runtime` with the scripted harness of `Polianka.Test.SettingsEdge`). Sessions are
  # stopped: a pick is stored on the row for the next start.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Mirror
  alias Polianka.Records.{Settings, Store, Switch}
  alias Polianka.Test.SettingsEdge.Harness

  @models ~w(claude-opus-4-7 claude-sonnet-5-5 claude-haiku-5-5)
  @levels ~w(low medium high)

  setup do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    Application.put_env(:polianka, :user_jcode_home, "/nonexistent/pe-test-jcode-home")
    {:ok, agent} = Agent.start_link(fn -> %{model: "claude-haiku-5-5", effort: "low", refuse: false} end)
    :persistent_term.put({Harness, :agent}, agent)
    :persistent_term.put({Harness, :test}, self())
    on_exit(fn -> Application.delete_env(:polianka, Settings) end)
    :ok
  end

  @tag timeout: 600_000
  property("session settings pass the reconciler kit", do: check_reconciler(adapter("session_settings")))

  @tag timeout: 600_000
  property("topic settings pass the reconciler kit", do: check_reconciler(adapter("topic_settings")))

  defp adapter(kind) do
    %{
      reconciler: Settings.Reconciler,
      kinds: [kind],
      owner: Switch.owner("t1"),
      runner_opts: [name: Settings.runner()],
      setup: &setup_edge/1,
      teardown: fn _ -> stop_supervised(Process.get(:kit_rt)) end,
      write: &write(kind, &1, &2, &3),
      check: &holds(kind, &1),
      effects: fn ctx -> for {k, id} <- Enum.sort(ctx.keys), do: {id, have(k, id)} end
    }
  end

  # a runtime per run with topic t1, settings writes going to the kit's store
  defp setup_edge(store) do
    root = Path.join(System.tmp_dir!(), "pe-kit-set-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    # one atom per kit run, test-only
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"kitset#{System.unique_integer([:positive])}"
    Application.put_env(:polianka, Settings, store: store, edge: name)
    me = self()

    opts = [
      name: name,
      root: root,
      edge: "e1",
      start: fn o ->
        send(me, {:start, o})
        {:ok, self()}
      end,
      stop: fn _ -> :ok end,
      launch_attempts: 1,
      session: Harness,
      publish: fn _sid, _topic, _ev -> :ok end
    ]

    start_supervised!({Runtime, opts}, id: name)
    Polianka.TestLease.hold(name, ["t1"])
    Process.put(:kit_rt, name)
    Process.put(:kit_sessions, MapSet.new())
    nil
  end

  defp write("session_settings", _ctx, slot, n) do
    sid = "s#{slot}"
    spawn_session(sid)
    want = %{"model" => "anthropic/" <> Enum.at(@models, rem(n, 3)), "thinking" => Enum.at(@levels, rem(n, 3))}
    {:ok, _} = Settings.record("session_settings", sid, "t1", "lili", want, "kit pick #{n}")
    {"session_settings", sid}
  end

  defp write("topic_settings", _ctx, slot, n) do
    t = "t#{slot}"
    {:ok, _} = Settings.record("topic_settings", t, "t1", "lili", %{"llm_ranking" => ["m#{n}"]}, "kit #{n}")
    {"topic_settings", t}
  end

  defp spawn_session(sid) do
    seen = Process.get(:kit_sessions)

    unless MapSet.member?(seen, sid) do
      rt = Process.get(:kit_rt)
      Runtime.handle(rt, %{"op" => "spawn", "session" => sid, "topic" => "t1", "role" => "worker", "name" => sid})
      Polianka.TestWait.until(fn -> is_map(row(sid)) end)
      Process.put(:kit_sessions, MapSet.put(seen, sid))
    end
  end

  defp row(sid) do
    {:ok, r} = Settings.in_edge("t1", fn st -> {Mirror.row(st, sid), st} end)
    r
  end

  defp have("session_settings", sid), do: Map.take(row(sid) || %{}, ~w(model thinking))

  defp have("topic_settings", t) do
    {:ok, s} = Settings.in_edge("t1", fn st -> {get_in(Map.get(st, :topic_settings, %{}), [t]), st} end)
    s
  end

  defp model_name(nil), do: nil
  defp model_name(m), do: m |> String.split(["/", ":"]) |> List.last()

  # the edge holds the last wanted version of every live key
  defp holds(kind, ctx) do
    for {^kind, id} <- ctx.keys, w = Store.get(ctx.store, kind, id, "wanted"), w.state != "ending" do
      have = have(kind, id)

      case kind do
        "session_settings" ->
          # the edge stores the model in its own provider spelling ("claude:" for "anthropic/")
          assert model_name(have["model"]) == model_name(w.data["model"]) and have["thinking"] == w.data["thinking"],
                 "#{id} runs #{inspect(have)}, wanted v#{w.version} #{inspect(w.data)}"

        "topic_settings" ->
          assert have["llm_ranking"] == w.data["llm_ranking"], "#{id} holds #{inspect(have)}, wanted #{inspect(w.data)}"
      end
    end
  end
end
