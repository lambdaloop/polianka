defmodule PoliankaWeb.Account do
  @moduledoc """
  Web account (TS auth_routes.py): password change, signed-in sessions, sign out everywhere, and the
  login brute-force limit (robustness 9). The imported hub.db users stay read-only (`Polianka.Auth`);
  a changed password is an argon2 hash override in `HubSettings` ("password:<user>"), which wins over
  hub.db. Each login is recorded ("logins": id, user, at, ip, ua); its id is the LiveView
  `live_socket_id`, so revoking it disconnects open pages, and `RequireLogin` drops cookies whose
  login id is in "revoked_logins" (a deny list, so cookies from before tracking stay valid).
  """
  alias Polianka.Fs
  alias Polianka.Persist.Raw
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

  # ---------------------------------------------------------------- first account

  @doc "Is there any account (a password override in HubSettings or a hub.db user)?"
  def any_user? do
    Enum.any?(Map.keys(HubSettings.all()), &String.starts_with?(&1, "password:")) or
      map_size(Polianka.Auth.users()) > 0
  end

  @doc "The file that holds the one-time token of the first-account form."
  def setup_token_path, do: Path.join(Polianka.Config.get(:data_dir), "setup_token")

  @doc """
  While there is no account, make sure the setup token file exists (0600, reused if present) and
  return `{:ok, path}`; `:exists` once an account exists.
  """
  def ensure_setup_token do
    path = setup_token_path()

    cond do
      any_user?() ->
        :exists

      File.exists?(path) ->
        {:ok, path}

      true ->
        Fs.mkdir_p!(Path.dirname(path))
        tmp = path <> ".tmp"
        Raw.write!(:secret, tmp, Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false))
        File.chmod(tmp, 0o600)
        Raw.rename!(:secret, tmp, path)
        {:ok, path}
    end
  end

  @user_re ~r/^[a-z][a-z0-9_.-]{0,31}$/

  @spec create_first_user(String.t(), String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def create_first_user(user, pass, confirm, token) do
    with :ok <- check_setup_token(token),
         :ok <- check_new_account(user, pass, confirm) do
      HubSettings.put("password:" <> user, Argon2.hash_pwd_salt(pass))
      File.rm(setup_token_path())
      :ok
    end
  end

  defp check_setup_token(token) do
    expected =
      case File.read(setup_token_path()) do
        {:ok, t} -> String.trim(t)
        _ -> ""
      end

    cond do
      any_user?() -> {:error, "An account already exists: sign in instead."}
      expected != "" and Plug.Crypto.secure_compare(expected, String.trim(token || "")) -> :ok
      true -> {:error, "Wrong setup token."}
    end
  end

  defp check_new_account(user, pass, confirm) do
    cond do
      not Regex.match?(@user_re, user || "") ->
        {:error, "The username needs lowercase letters, digits, '_', '.' or '-', starting with a letter."}

      String.length(pass || "") < 8 ->
        {:error, "The password needs at least 8 characters."}

      pass != confirm ->
        {:error, "The two passwords differ."}

      true ->
        :ok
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

  # Failure times per key in a public duplicate_bag ETS table ({key, t}: parallel failed logins each add
  # a row, none is lost). The table is owned by a supervised Agent under Polianka.Aux, started on first
  # use with a fixed child id, so two racing first callers cannot create two owners.
  @rl :polianka_login_fails
  @prune_over 1_000

  def reset_limits, do: :ets.delete_all_objects(table())

  defp table do
    if :ets.whereis(@rl) == :undefined, do: ensure_table()
    @rl
  end

  defp ensure_table do
    spec = %{
      id: __MODULE__.LimitsTable,
      start:
        {Agent, :start_link,
         [fn -> :ets.new(@rl, [:named_table, :public, :duplicate_bag, write_concurrency: true]) end]}
    }

    Supervisor.start_child(Polianka.Aux, spec)
    :ok
  end

  # failure times for `key`, newest first
  defp times(key), do: table() |> :ets.lookup(key) |> Enum.map(&elem(&1, 1)) |> Enum.sort(:desc)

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
    :ets.insert(table(), {key, t})
    if :ets.info(@rl, :size) > @prune_over, do: prune(t)
    :ok
  end

  defp prune(t), do: :ets.select_delete(@rl, [{{:_, :"$1"}, [{:<, :"$1", t - @fail_window_ms}], [true]}])

  @doc "Failed sign-ins within the window, all addresses (for /metrics)."
  def failed_count do
    t = System.monotonic_time(:millisecond)
    :ets.select_count(table(), [{{:_, :"$1"}, [{:>=, :"$1", t - @fail_window_ms}], [true]}])
  end

  def succeeded(key), do: :ets.delete(table(), key) && :ok
end
