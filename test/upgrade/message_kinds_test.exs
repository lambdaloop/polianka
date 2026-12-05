defmodule Polianka.Upgrade.MessageKindsTest do
  @moduledoc """
  A hot load runs `code_change/3` on the live state and then every message kind reaches the new code. For each
  module listed below the previous state is migrated and then handed every message clause the module defines
  (`handle_call/cast/info/continue`), straight to the callbacks: none may crash and each must keep the current
  `State` struct.

  Completeness: the clause heads of the module source are read, and a message kind (tag and tuple size of the
  first argument) without a sample here fails the test, so a new clause comes with a message that exercises it.
  The modules are the ones whose state used to be a plain map (or nil), the case where a missed field crashes
  only after a reload. Every other snapshot module gets the unknown-message check at the bottom.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  setup do
    # the owner tables and the pubsub the callbacks use, as init/1 and the application start them
    {:ok, _} = Polianka.Topic.Tables.init(nil)
    {:ok, _} = PoliankaWeb.SessionLive.LiveText.init(nil)
    if Process.whereis(Polianka.PubSub) == nil, do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    :ok
  end

  alias Polianka.Persist.Latest.Index
  alias Polianka.Topic.Tables
  alias PoliankaWeb.{PageCache, PageWarmer}
  alias PoliankaWeb.SessionLive.LiveText

  # module => {previous-version state, [{callback, message}]}
  @mods [Index, Tables, PageCache, PageWarmer, LiveText]

  defp cases do
    %{
      Index =>
        {%{"/tmp/f" => {self(), self()}},
         [
           {:handle_call, {:put, "/tmp/g", self(), self()}},
           {:handle_call, {:get, "/tmp/f"}},
           {:handle_info, {:DOWN, make_ref(), :process, self(), :normal}}
         ]},
      Tables =>
        {nil,
         [
           {:handle_call, {:create, "t_msgkinds"}},
           {:handle_call, {:drop, "t_msgkinds"}},
           {:handle_info, :heir},
           {:handle_info, :heir_ensure},
           {:handle_info, {:DOWN, make_ref(), :process, self(), :normal}}
         ]},
      PageCache =>
        {%{vsn: nil, dirty: %{}},
         [
           {:handle_continue, :vsn},
           {:handle_info, {:folded, "t_msgkinds"}},
           {:handle_info, {:folded, "t_msgkinds", [:session]}},
           {:handle_info, :vsn},
           {:handle_info, {:rewarm, "t_msgkinds"}},
           {:handle_info, {:resub, false}},
           {:handle_info, {:resub, true}},
           {:handle_info, {:DOWN, make_ref(), :process, self(), :normal}}
         ]},
      PageWarmer =>
        {%{},
         [
           {:handle_info, :warm},
           {:handle_info, :overviews},
           {:handle_info, {Polianka.Topic.Warmer, :wait, :warm, 1, 1, 0}}
         ]},
      LiveText =>
        {%{watchers: %{}, subs: %{}, buf: %{}, timer: nil},
         [
           {:handle_call, {:watch, self(), "t_msgkinds", "n_msgkinds"}},
           {:handle_info, {:stream, "n_msgkinds", %{"ev" => "text_delta", "text" => "hi"}}},
           {:handle_info,
            {:ext_stream, "t_msgkinds",
             %{
               "node" => "n_msgkinds",
               "ev" => %{"type" => "message_update", "delta" => %{"type" => "text_delta", "delta" => "x"}}
             }}},
           {:handle_info, :flush},
           {:handle_info, {:unsub, "node:n_msgkinds"}},
           {:handle_info, :resub},
           {:handle_info, {:DOWN, make_ref(), :process, self(), :normal}}
         ]}
    }
  end

  @callbacks [:handle_call, :handle_cast, :handle_info, :handle_continue]

  for mod <- @mods do
    @mod mod

    test "#{inspect(mod)}: every message kind after code_change keeps the State struct" do
      mod = @mod
      {old, msgs} = cases()[mod]
      assert {:ok, st0} = mod.code_change(0, old, [])
      state = Module.safe_concat(mod, State)
      assert %{__struct__: ^state} = st0

      capture_log(fn ->
        Enum.reduce(msgs, st0, fn {fun, msg}, st ->
          args = if fun == :handle_call, do: [msg, {self(), make_ref()}, st], else: [msg, st]
          res = apply(mod, fun, args)
          assert {new, _} = state_of(res), "#{inspect(mod)}.#{fun}(#{inspect(msg)}) returned #{inspect(res)}"
          assert %{__struct__: ^state} = new
          new
        end)
      end)
    end

    test "#{inspect(mod)}: every handle clause kind has a sample message" do
      {_, msgs} = cases()[@mod]
      sampled = for {fun, msg} <- msgs, into: MapSet.new(), do: {fun, kind(msg)}
      defined = clause_kinds(@mod)
      assert defined != [], "no handle clauses found in the source of #{inspect(@mod)}"
      missing = for {fun, k} <- defined, k != :any, not MapSet.member?(sampled, {fun, k}), do: {fun, k}
      assert missing == [], "#{inspect(@mod)} has message clauses with no sample: #{inspect(missing)}"
    end
  end

  # the snapshot modules that keep a state: an unknown message never crashes a module that has a catch-all
  test "an unknown message after code_change is ignored by every snapshot module with a catch-all handle_info" do
    for {mod, {old, _}} <- cases(), {:handle_info, :any} in clause_kinds(mod) do
      {:ok, st} = mod.code_change(0, old, [])
      assert {:noreply, ^st} = mod.handle_info(:__unknown_message__, st)
    end
  end

  defp state_of({:reply, _, st}), do: {st, :reply}
  defp state_of({:reply, _, st, _}), do: {st, :reply}
  defp state_of({:noreply, st}), do: {st, :noreply}
  defp state_of({:noreply, st, _}), do: {st, :noreply}
  defp state_of(other), do: other

  # tag and tuple size of a runtime message
  defp kind(msg) when is_atom(msg), do: msg

  defp kind(msg) when is_tuple(msg) and tuple_size(msg) > 0 and is_atom(elem(msg, 0)),
    do: {elem(msg, 0), tuple_size(msg)}

  defp kind(_), do: :other

  # the same for the first argument of each handle_* clause in the module source
  defp clause_kinds(mod) do
    src = mod.module_info(:compile)[:source] |> to_string()
    ast = src |> File.read!() |> Code.string_to_quoted!()

    body =
      ast
      |> collect_modules()
      |> Enum.find_value(fn {name, body} -> if name == mod, do: body end)

    for {:def, _, [head | _]} <- List.wrap(block(body)),
        {fun, _, [msg | _]} <- [strip_when(head)],
        fun in @callbacks,
        do: {fun, pattern_kind(msg)}
  end

  defp collect_modules(ast) do
    {_, acc} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [{:__aliases__, _, parts}, [do: body]]} = node, acc ->
          {node, [{Module.safe_concat(parts), body} | acc]}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp block({:__block__, _, forms}), do: forms
  defp block(form), do: [form]

  defp strip_when({:when, _, [head | _]}), do: head
  defp strip_when(head), do: head

  defp pattern_kind(a) when is_atom(a), do: a
  defp pattern_kind({a, b}), do: tuple_kind([a, b])
  defp pattern_kind({:{}, _, elems}), do: tuple_kind(elems)
  defp pattern_kind({:=, _, [l, r]}), do: if(pattern_kind(l) == :any, do: pattern_kind(r), else: pattern_kind(l))
  defp pattern_kind({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: :any
  defp pattern_kind(_), do: :other

  defp tuple_kind([first | _] = elems) do
    case first do
      a when is_atom(a) -> {a, length(elems)}
      {:__aliases__, _, parts} -> {Module.safe_concat(parts), length(elems)}
      _ -> :other
    end
  end
end
