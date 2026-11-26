defmodule PoliankaWeb.SettingsLive do
  @moduledoc "/settings : account, sign-ins, workstations, default models, data saver, about (port of hub settings.html)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.{Account, ConfigRows, HubSettings, SessionModels}

  @impl true
  def mount(_params, session, socket) do
    user = session["user"] || socket.assigns[:current_user]
    {:ok, socket |> assign(user: user, me: session["live_socket_id"], flash_msg: nil, token: nil, page_title: "Settings") |> load()}
  end

  defp load(s) do
    s
    |> Pages.assign_read(:workstations, :workstations, [], [])
    |> Pages.assign_read(:pending, :pairings_pending, [], [])
    |> Pages.assign_read(:about, :about, [], nil)
    |> assign(flags: Polianka.Flags.all(), config: ConfigRows.grouped(ConfigRows.rows()), config_errors: Polianka.Config.errors(), logins: Account.logins(s.assigns.user), models: SessionModels.get(nil),
              data_saver: ds_mode(HubSettings.get("data_saver:" <> to_string(s.assigns.user), "auto")))
  end

  defp say(s, m), do: s |> assign(:flash_msg, m) |> load()

  @impl true
  def handle_event("password", %{"old" => o, "new" => n, "confirm" => c}, s) do
    {:noreply, say(s, case Account.change_password(s.assigns.user, o, n, c) do :ok -> "Password changed."; {:error, m} -> m end)}
  end

  def handle_event("revoke_login", %{"id" => id}, s), do: (Account.revoke(s.assigns.user, id); {:noreply, say(s, "Signed out that device.")})
  def handle_event("revoke_others", _, s), do: (Account.revoke_all(s.assigns.user, s.assigns.me); {:noreply, say(s, "Signed out every other device.")})

  def handle_event("add_host", %{"alias" => a}, s) do
    case Pages.action(:add_workstation, [a]) do
      {:ok, tok} -> {:noreply, s |> assign(token: %{alias: String.trim(a), token: tok}) |> say("Token minted: copy it now, it is shown once.")}
      {:error, m} -> {:noreply, say(s, Pages.format_err(m))}
    end
  end

  def handle_event("revoke_host", %{"alias" => a}, s) do
    {:noreply, say(s, case Pages.action(:revoke_workstation, [a]) do {:ok, _} -> "Revoked #{a}."; {:error, m} -> Pages.format_err(m) end)}
  end

  def handle_event("models", params, s) do
    case SessionModels.parse_form(params) do
      {:ok, m} -> SessionModels.put(nil, m); {:noreply, say(s, "Default models saved.")}
      {:error, m} -> {:noreply, say(s, m)}
    end
  end

  # 112: auto / on / off; app.js mirrors the mode into localStorage plk.ds and applies it (cookie plk_ds, html.data-saver)
  def handle_event("data_saver", %{"mode" => m}, s) when m in ~w(auto on off) do
    HubSettings.put("data_saver:" <> to_string(s.assigns.user), m)
    {:noreply, say(s, "Data saver: #{m}.")}
  end

  def handle_event("data_saver", _, s), do: {:noreply, s}

  # the user layer file is the writer: a blank value removes the key (back to the layer below)
  def handle_event("config", %{"key" => k, "value" => v}, s) do
    r =
      with {:ok, val} <- if(String.trim(v) == "", do: {:ok, nil}, else: ConfigRows.parse(k, v)),
           do: Polianka.Config.write_user(String.to_existing_atom(k), val)

    {:noreply, say(s, case r do :ok -> "#{k} saved to the user config."; {:error, m} -> m end)}
  rescue
    ArgumentError -> {:noreply, say(s, "#{k}: unknown key")}
  end

  defp ds_mode(true), do: "on"
  defp ds_mode(m) when m in ~w(auto on off), do: m
  defp ds_mode(_), do: "auto"

  @impl true
  def handle_info(_, s), do: {:noreply, s}

  defp kb(n) when is_integer(n), do: "#{Float.round(n / 1_048_576, 1)} MB"
  defp kb(_), do: "?"

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic}>
    <div id="settings">
      <div class="page-head"><div><h1>Settings</h1><div class="sub">Signed in as {@user}.</div></div></div>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>

      <section class="card" id="account"><h2>Password</h2>
        <form phx-submit="password" id="pw-form">
          <input type="password" name="old" placeholder="Current password" autocomplete="current-password"/>
          <input type="password" name="new" placeholder="New password (8+)" autocomplete="new-password"/>
          <input type="password" name="confirm" placeholder="Repeat new password" autocomplete="new-password"/>
          <button class="btn">Change</button>
        </form>
      </section>
      <section class="card" id="logins"><h2>Signed-in devices</h2>
        <div :for={l <- @logins} class="small" id={"login-#{l["id"]}"}>
          {l["at"]} · {l["ip"]} · <span class="muted">{l["ua"]}</span>
          <span :if={l["id"] == @me} class="chip">this device</span>
          <button :if={l["id"] != @me} class="btn" phx-click="revoke_login" phx-value-id={l["id"]}>Sign out</button>
        </div>
        <p :if={@logins == []} class="muted">No sign-ins recorded.</p>
        <button class="btn" phx-click="revoke_others" id="revoke-others">Sign out all other devices</button>
      </section>
      <section class="card" id="workstations"><h2>Workstations</h2>
        <p :if={@pending != []} class="small">Pending pairing: <a :for={p <- @pending} href={"/pair/#{p["code"]}"} class="chip">{p["code"]}</a></p>
        <div :for={h <- @workstations} class="small" id={"host-#{h["alias"]}"}>
          <strong>{h["alias"]}</strong> <span class="muted">{h["hostname"]} {h["source"]}</span>
          <span :if={h["revoked_at"]} class="chip">revoked</span>
          <button :if={!h["revoked_at"] and h["source"] == "paired"} class="btn" phx-click="revoke_host" phx-value-alias={h["alias"]} data-confirm={"Revoke #{h["alias"]}?"}>Revoke</button>
        </div>
        <form phx-submit="add_host" id="add-host"><input name="alias" placeholder="workstation name"/><button class="btn">Add token</button></form>
        <pre :if={@token} id="new-token">{@token.alias}: {@token.token}</pre>
      </section>

      <section class="card" id="models"><h2>Default models for new sessions</h2>
        <form phx-submit="models" id="models-form">
          <div :for={m <- SessionModels.modes()} class="small">
            <label>{m}</label>
            <input name={"model_#{m}"} value={get_in(@models, [m, "model"])} placeholder="model"/>
            <select name={"thinking_#{m}"}>
              <option value="">thinking: default</option>
              <option :for={t <- SessionModels.thinking_levels()} value={t} selected={get_in(@models, [m, "thinking"]) == t}>{t}</option>
            </select>
          </div>
          <button class="btn">Save</button>
        </form>
      </section>

      <section class="card" id="data-saver"><h2>Data saver</h2>
        <p class="small">Load images and media only on tap. Auto turns it on when the browser asks to save data or the connection is 2G/3G. Mode: <strong>{@data_saver}</strong> · <span id="ds-state"></span></p>
        <div class="seg" role="group" aria-label="Data saver" id="ds-mode" data-ds-mode={@data_saver}>
          <button :for={m <- ~w(auto on off)} type="button" class="btn" id={"ds-#{m}"} data-set-ds={m} phx-click="data_saver" phx-value-mode={m} aria-pressed={to_string(@data_saver == m)}>{String.capitalize(m)}</button>
        </div>
      </section>

      <.paths_in_use flags={@flags}/>
      <.config_rows groups={@config} errors={@config_errors}/>
      <section :if={@about} class="card" id="about"><h2>About</h2>
        <div class="small">Version {@about.version} · core.db {kb(@about.db_bytes)} ·
          last backup {if @about.last_backup, do: @about.last_backup.at, else: "never"}</div>
      </section>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  attr :groups, :list, required: true
  attr :errors, :map, required: true

  defp config_rows(assigns) do
    ~H"""
    <section class="card" id="config"><h2>Configuration</h2>
      <p class="small muted">Every tunable with its effective value and the layer that decides it
        (test, topic, project file, user file, app env, default). Saving writes the user file <code>~/.config/polianka/config.toml</code>;
        a blank value removes the key.</p>
      <p :for={{layer, msgs} <- @errors} class="small" id={"config-invalid-#{layer}"}>The {layer} file is ignored: {Enum.join(msgs, "; ")}</p>
      <details :for={{group, rows} <- @groups} id={"config-#{group}"}>
        <summary>{group} ({length(rows)})</summary>
        <div :for={r <- rows} class="small" id={"cfg-#{r.key}"}>
          <strong>{r.key}</strong> <span class="chip" data-source={r.source}>{r.source}</span>
          <form :if={r.editable} phx-submit="config"><input type="hidden" name="key" value={r.key}/>
            <input name="value" value={r.value} aria-label={r.key}/> <button class="btn">Save</button></form>
          <code :if={!r.editable}>{r.value}</code>
          <span class="muted">{r.doc}</span>
        </div>
      </details>
    </section>
    """
  end

  attr :flags, :list, required: true

  defp paths_in_use(assigns) do
    ~H"""
    <section class="card" id="paths-in-use"><h2>Paths in use</h2>
      <p :if={@flags == []} class="small muted">No switchable paths right now.</p>
      <div :for={f <- @flags} class="small" id={"flag-#{f.flag}"}>
        <strong>{f.flag}</strong> default {if f.default, do: "on", else: "off"}
        <span :if={f.topics != []}> · flipped for {Enum.join(f.topics, ", ")}</span>
        <span class="muted"> · step {f.owner_step}, remove by {f.remove_by}</span>
      </div>
    </section>
    """
  end
end
