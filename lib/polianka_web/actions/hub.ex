defmodule PoliankaWeb.Actions.Hub do
  @moduledoc """
  Hub pages lane: pairing, workstations, presence.
  """
  alias PoliankaWeb.Actions.Cmd

  # ------------------------------------------------------------------ hub pages lane (settings, pair, presence)

  @doc "Approve or deny a pairing code from the /pair page (TS pairing.decide via web)."
  def decide_pair(code, approve?) do
    {:ok, PoliankaWeb.ExtHttp.HostStore.decide(code, approve? == true, "web")}
  rescue
    e in PoliankaWeb.ExtHttp.HostStore.PairError -> {:error, e.detail}
  end

  @doc "Mint a token for a workstation alias (TS settings add host): `{:ok, token}` shown once."
  def add_workstation(alias) do
    a = String.trim(alias || "")

    if Regex.match?(~r/\A[A-Za-z0-9._-]{1,40}\z/, a),
      do: {:ok, PoliankaWeb.ExtHttp.HostStore.add_host(a)},
      else: {:error, "Name: letters, digits, dot, dash or underscore (max 40)."}
  end

  @doc "Revoke every token of a workstation alias."
  def revoke_workstation(alias),
    do:
      (
        PoliankaWeb.ExtHttp.HostStore.revoke_host(alias)
        {:ok, alias}
      )

  @doc "Presence I am here / away / auto (TS /api/topics/{tid}/presence): `presence {state, until?}` topic op."
  def set_presence(tid, state, opts \\ []) do
    if state in ~w(present away auto),
      do: Cmd.topic_cmd(tid, "presence", Cmd.drop_nil(%{"state" => state, "until" => Cmd.blank(opts[:until])}), opts),
      else: {:error, {:bad_arg, "state: present|away|auto"}}
  end

  @doc "Unarchive a topic from the web (archive page)."
  def unarchive_topic(tid, _opts \\ []) do
    case PoliankaWeb.ExtHttp.Ops.unarchive_topic(tid, "human", "web") do
      {:ok, m} -> {:ok, m}
      {:error, _code, %{} = m} -> {:error, m["detail"] || m["error"] || "unarchive failed"}
    end
  end
end
