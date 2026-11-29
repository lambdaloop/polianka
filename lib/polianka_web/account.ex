defmodule PoliankaWeb.Account do
  @moduledoc """
  Web account (TS auth_routes.py): password change, signed-in sessions, sign out everywhere, and the
  login brute-force limit (robustness 9). The imported hub.db users stay read-only (`Polianka.Auth`);
  a changed password is an argon2 hash override in `HubSettings` ("password:<user>"), which wins over
  hub.db. Each login is recorded ("logins": id, user, at, ip, ua); its id is the LiveView
  `live_socket_id`, so revoking it disconnects open pages, and `RequireLogin` drops cookies whose
  login id is in "revoked_logins" (a deny list, so cookies from before tracking stay valid).
  """
  alias PoliankaWeb.HubSettings

  @max_logins 50
  @fail_window_ms 300_000
  @max_fails 5

  # ---------------------------------------------------------------- passwords

  def verify(user, pass) when is_binary(user) and is_binary(pass) do
    case HubSettings.get("password:" <> user) do
      h when is_binary(h) -> if Argon2.verify_pass(pass, h), do: {:ok, user}, else: :error
      _ -> Polianka.Auth.verify(user, pass)
    end
  end

  def verify(_, _), do: :error

  @spec change_password(String.t(), String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def change_password(user, old, new, confirm) do
    cond do
      verify(user, old || "") == :error -> {:error, "The current password is wrong."}
      String.length(new || "") < 8 -> {:error, "The new password needs at least 8 characters."}
      new != confirm -> {:error, "The two new passwords differ."}
      true -> HubSettings.put("password:" <> user, Argon2.hash_pwd_salt(new)) && :ok
    end
  end

  # ---------------------------------------------------------------- logins

  def record_login(user, id, ip, ua) do
    row = %{
      "id" => id,
      "user" => user,
      "at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "ip" => ip,
      "ua" => String.slice(ua || "", 0, 160)
    }

    HubSettings.update("logins", [], fn l -> Enum.take([row | List.wrap(l)], @max_logins) end)
    :ok
  end

  def logins(user), do: Enum.filter(List.wrap(HubSettings.get("logins", [])), &(&1["user"] == user))

  @doc "Is this login id still valid (not revoked)?"
  def valid?(nil), do: true
  def valid?(id), do: id not in List.wrap(HubSettings.get("revoked_logins", []))

  defp deny(ids), do: HubSettings.update("revoked_logins", [], &Enum.take(ids ++ List.wrap(&1), 500))

  def revoke(user, id) do
    HubSettings.update("logins", [], fn l -> Enum.reject(List.wrap(l), &(&1["user"] == user and &1["id"] == id)) end)
    deny([id])
    kick(id)
    :ok
  end

  @doc "Sign out everywhere except `keep` (the current login id, or nil for all)."
  def revoke_all(user, keep \\ nil) do
    gone = Enum.reject(logins(user), &(&1["id"] == keep))
    HubSettings.update("logins", [], fn l -> Enum.reject(List.wrap(l), &(&1["user"] == user and &1["id"] != keep)) end)
    deny(Enum.map(gone, & &1["id"]))
    Enum.each(gone, &kick(&1["id"]))
    length(gone)
  end

  # live sockets of a revoked login drop now; no endpoint (tests, scripts) is fine
  defp kick(id) do
    PoliankaWeb.Endpoint.broadcast(id, "disconnect", %{})
  rescue
    ArgumentError -> :ok
  end

  # ---------------------------------------------------------------- brute-force limit

  # Failure times per key in a public ETS table (a persistent_term rewrite per failed login made every
  # attempt a VM-wide GC scan). The owner is a small task under Polianka.Tasks.
  @rl :polianka_login_fails
  @prune_over 1_000

  def reset_limits, do: :ets.delete_all_objects(table())

  defp table do
    if :ets.whereis(@rl) == :undefined do
      me = self()

      {:ok, pid} =
        Task.Supervisor.start_child(Polianka.Tasks, fn ->
          try do
            :ets.new(@rl, [:named_table, :public, :set, write_concurrency: true])
          rescue
            ArgumentError -> :ok
          end

          send(me, {@rl, :ready})
          # owns the table for the life of the node
          receive do
            :stop -> :ok
          end
        end)

      receive do
        {@rl, :ready} -> :ok
      after
        1000 -> Process.exit(pid, :kill)
      end
    end

    @rl
  end

  defp times(key) do
    case :ets.lookup(table(), key) do
      [{_, l}] -> l
      [] -> []
    end
  end

  # Keyed per {client ip, username} (any term works): behind `tailscale serve` many people share one
  # proxy address, so a per-ip hard lockout would lock the owner out too. After @max_fails failures
  # within the window each further try waits an exponential backoff (5 s, 10 s, ... capped at 5 min)
  # counted from the latest failure, instead of a fixed lockout.
  @backoff_base_ms 5_000

  @doc "ms until `key` may try again (0 = now)."
  def retry_after(key) do
    t = System.monotonic_time(:millisecond)
    recent = Enum.filter(times(key), &(t - &1 <= @fail_window_ms))
    n = length(recent)
    if n < @max_fails, do: 0, else: max(0, hd(recent) + backoff_ms(n) - t)
  end

  @doc "Backoff after `n` recent failures."
  def backoff_ms(n) when n < @max_fails, do: 0
  def backoff_ms(n), do: min(@fail_window_ms, @backoff_base_ms * Integer.pow(2, min(n - @max_fails, 16)))

  def limited?(key), do: retry_after(key) > 0

  def failed(key) do
    t = System.monotonic_time(:millisecond)
    recent = Enum.filter(times(key), &(t - &1 <= @fail_window_ms))
    :ets.insert(table(), {key, [t | recent]})
    if :ets.info(@rl, :size) > @prune_over, do: prune(t)
    :ok
  end

  defp prune(t) do
    for {k, l} <- :ets.tab2list(@rl), not Enum.any?(l, &(t - &1 <= @fail_window_ms)), do: :ets.delete(@rl, k)
  end

  @doc "Failed sign-ins within the window, all addresses (for /metrics)."
  def failed_count do
    t = System.monotonic_time(:millisecond)
    table() |> :ets.tab2list() |> Enum.flat_map(&elem(&1, 1)) |> Enum.count(&(t - &1 <= @fail_window_ms))
  end

  def succeeded(key), do: :ets.delete(table(), key) && :ok
end
