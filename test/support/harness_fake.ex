defmodule Polianka.Test.HarnessFake do
  @moduledoc """
  A harness with no daemon, socket or file: implements every callback of every `Polianka.Harness` behaviour
  so the contract test can prove the runtime depends on nothing but the behaviours. Each call is recorded
  in the calling process (`calls/0`) and answers with the value set by `stub/2` (default `:ok`), bodies are
  built as `%{fake: kind}` maps that `kind/1` and `setting/1` read back.
  """
  @groups [
    Polianka.Harness,
    Polianka.Harness.Wire,
    Polianka.Harness.Session,
    Polianka.Harness.Control,
    Polianka.Harness.Models,
    Polianka.Harness.Home
  ]
  for g <- @groups, do: @behaviour(g)

  @doc "The calls this process made, oldest first, as `{name, args}`."
  def calls, do: Enum.reverse(Process.get(:harness_fake_calls, []))

  @doc "Answer `name` with `value` in this process."
  def stub(name, value), do: Process.put({:harness_fake_stub, name}, value)

  defp rec(name, args) do
    Process.put(:harness_fake_calls, [{name, args} | Process.get(:harness_fake_calls, [])])
    Process.get({:harness_fake_stub, name}, :ok)
  end

  # builders: bodies are data the fake reads back
  def abort(by), do: %{fake: :abort, by: by}
  def steer_text(text, urgent), do: %{fake: :steer, text: text, urgent: urgent}
  def clear, do: %{fake: :clear}
  def cancel_all_queued, do: %{fake: :cancel_all_queued}
  def set_model(spec), do: %{fake: :set_model, value: spec}
  def set_effort(level), do: %{fake: :set_effort, value: level}
  def compact, do: %{fake: :compact}
  def history, do: %{fake: :history}
  def send_quiet(text), do: %{fake: :send_quiet, text: text}
  def setting(%{fake: k, value: v}) when k in [:set_model, :set_effort], do: v
  def setting(_), do: nil
  def pop_stopped_by(%{by: by} = body), do: {by, Map.delete(body, :by)}
  def pop_stopped_by(body), do: {nil, body}
  def kind(%{fake: k}) when k in [:abort, :cancel_all_queued, :set_model, :set_effort], do: k
  def kind(_), do: :other

  def steer_urgent?(%{"actor" => a}) when a in ["human", "lili"], do: true
  def steer_urgent?(_), do: false

  def model_spec(provider, id), do: "#{provider}:#{id}"
  def provider_of_model(id), do: id |> String.split(["-", ":"]) |> hd()
  def provider_key(name), do: name
  def split_model(m), do: {provider_of_model(m), m}
  def effort(level), do: to_string(level)

  # everything else records the call and answers its stub
  @plain [
    {:ensure, 1},
    {:binary, 1},
    {:binary_id, 1},
    {:launched_binary_id, 1},
    {:stale_binary?, 2},
    {:stale_config?, 2},
    {:stale_sandbox, 1},
    {:reap, 1},
    {:reap, 2},
    {:sweep, 3},
    {:note_lost, 2},
    {:take_lost_note, 1},
    {:lost_text, 1},
    {:ghosts?, 1},
    {:kill_ghosts, 1},
    {:child_procs, 1},
    {:procs, 1},
    {:edge_id, 0},
    {:handshake, 1},
    {:adopt, 4},
    {:request, 3},
    {:cast, 2},
    {:detach, 1},
    {:pause, 1},
    {:resume, 1},
    {:send, 2},
    {:steer, 3},
    {:tool_result, 4},
    {:background_tool, 1},
    {:cancel_queued, 2},
    {:history, 1},
    {:peek, 2},
    {:mark_saved, 2},
    {:configure_tools, 2},
    {:control, 2},
    {:ask, 2},
    {:epoch, 1},
    {:apply_thinking, 2},
    {:refusal, 1},
    {:live, 2},
    {:unavailable_after_auth_refresh, 4},
    {:api_socket, 1},
    {:home_layout, 1},
    {:seed_home, 2},
    {:pin_effort, 2},
    {:follow_providers, 2}
  ]
  import Kernel, except: [send: 2]

  for {name, arity} <- @plain do
    args = Macro.generate_arguments(arity, __MODULE__)
    def unquote(name)(unquote_splicing(args)), do: rec(unquote(name), unquote(args))
  end
end
