defmodule Polianka.Tools.Defs do
  @moduledoc """
  Tool definitions loaded at compile time from `defs.json` (the source of truth, edited
  in place; `gen_defs.mjs` is only an optional importer from a TS tool table), minus the tools pruned in spec §4.2, ordered by §4.1 use.
  """
  alias Polianka.Human
  @path Path.join(__DIR__, "defs.json")
  @external_resource @path
  @raw @path |> File.read!() |> JSON.decode!()

  # §4.2: explore (idea/thread/cycle), treevee, skills, hub_rule, hub_result_update.
  # hub_action_cancel stays: Polianka.Tools routes it to the actions server and the TS
  # role table gives it to the manager, so defs and routing agree (still-open #13).
  @pruned ~w(hub_treevee hub_idea hub_thread hub_cycle propose_skill hub_rule hub_result_update)
  # §4.1 use order; the rest follow in TS table order.
  @top ~w(hub_status hub_send hub_watch hub_note contact_parent hub_worktree hub_spawn report_update hub_spec hub_claim)
  # old names, still callable (Polianka.Tools maps hub_claim/hub_note onto them) but not offered to agents
  @aliases ~w(hub_post hub_result)
  # Answered from the edge cache (else core).
  @reads ~w(hub_list hub_results hub_watches ledger_query)

  @by_name Map.new(@raw["defs"], &{&1["name"], &1})
  @order (@top ++ (Enum.map(@raw["defs"], & &1["name"]) -- @top)) -- (@pruned ++ @aliases)

  def pruned, do: @pruned
  def reads, do: @reads
  def names, do: @order

  def get(name) do
    case if(name in @pruned, do: nil, else: @by_name[name]) do
      nil -> nil
      d -> %{d | "description" => text(d["description"]), "parameters" => named(d["parameters"])}
    end
  end

  @doc """
  The tool names a session is offered: every session gets every tool, whatever its role, mode or
  preset. Tools only the manager may use (hub_spawn, hub_git, hub_approve...) refuse other callers in
  their own handlers.
  """
  def names_for(_role), do: @order

  @doc "What replaced a retired tool, for its refusal text; nil for any other name."
  def retired("hub_studio"),
    do:
      "hub_studio is gone: post each version as a hub_claim with its files as media; " <>
        "the next version of the same thing is hub_claim with revises (the first claim id), change and reason"

  def retired(_), do: nil

  @doc "jcode custom tool specs: name, description, JSON Schema parameters."
  def specs(role \\ nil) do
    for n <- names_for(role),
        d = @by_name[n],
        do: %{"name" => n, "description" => text(d["description"]), "parameters" => named(d["parameters"])}
  end

  # parameter descriptions are filled like the tool descriptions
  defp named(%{} = schema) do
    Map.new(schema, fn
      {"description", d} when is_binary(d) -> {"description", text(d)}
      {k, v} -> {k, named(v)}
    end)
  end

  defp named(list) when is_list(list), do: Enum.map(list, &named/1)
  defp named(other), do: other

  # the human's name (Polianka.Human) and the job scheduler's words (Polianka.Scheduler) as configured
  defp text(d), do: d |> Polianka.Scheduler.sub() |> Human.sub()
end
