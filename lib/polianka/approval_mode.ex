defmodule Polianka.ApprovalMode do
  @moduledoc """
  Who decides a topic's gated requests (`settings.approval_mode`). The mode never widens a bound: it only
  says who answers inside the bounds.

    * `manager_all` (default): the topic manager decides jobs, publish, upload, data_delete and session access
      requests above the hard floor (`Polianka.Broker.Floor`); one
      `approval.delegated` row per decision, no card to Lili.
    * `manager_routine_lili_irreversible`: the manager decides jobs and session access requests; publish, upload
      and data_delete stay Lili's card.
    * `human_all`: every gated request except session access is Lili's card.

  Session access requests (write paths, credentials) go to the manager in every mode (Lili 2026-12-03).

  Like `Polianka.ProjectRoots`, the edge reads a small JSON projection (`approval_modes.json`) written from the
  `topic.settings_changed` event. A topic with no row uses the `approval_mode_default` config key. A row that is
  not a known mode fails closed to `human_all`.
  """

  @modes ~w(manager_all manager_routine_lili_irreversible human_all)
  @manager_all ~w(jobs publish upload data_delete access fix_diff action)
  @manager_routine ~w(jobs access)

  @doc "The known modes."
  def modes, do: @modes

  @doc "True for a known mode name."
  def valid?(mode), do: is_binary(mode) and mode in @modes

  @doc "The mode of a topic with no setting: config `approval_mode_default`; an unknown value fails closed to `human_all`."
  def default do
    case Polianka.Config.get(:approval_mode_default) do
      mode when is_binary(mode) -> if valid?(mode), do: mode, else: "human_all"
      _ -> "manager_all"
    end
  end

  @doc "Whether the manager decides requests of class `cls` under `mode` (the code bounds still apply)."
  def manager_decides?(_mode, "access"), do: true
  def manager_decides?("manager_all", cls), do: cls in @manager_all
  def manager_decides?("manager_routine_lili_irreversible", cls), do: cls in @manager_routine
  def manager_decides?(_mode, _cls), do: false

  @doc "The mode of `topic`: its projection row, else `default/0`. A row that is not a known mode is `human_all`."
  def for_topic(topic, file \\ path()) do
    case load(file)[topic] do
      nil -> default()
      mode -> if valid?(mode), do: mode, else: "human_all"
    end
  end

  @doc "Default edge projection file (`<data_dir>/approval_modes.json`)."
  def path do
    dir = Polianka.Config.get(:data_dir) || Path.join(System.tmp_dir!(), "polianka")
    Path.join(dir, "approval_modes.json")
  end

  @doc "Record `topic`'s mode in the edge projection (atomic, under a global lock). Returns the map, or `{:error, reason}`."
  def record(topic, mode, file \\ path()) when is_binary(topic) and is_binary(mode) do
    :global.trans({{__MODULE__, file}, self()}, fn ->
      m = Map.put(load(file), topic, mode)

      case Polianka.Persist.put(:approval_modes, file, m) do
        :ok -> m
        {:error, _} = e -> e
      end
    end)
  end

  @doc false
  def load(file) do
    case Polianka.Persist.get(:approval_modes, file) do
      m when is_map(m) -> m
      _ -> %{}
    end
  end
end
