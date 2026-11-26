defmodule PoliankaWeb.ConfigSection do
  @moduledoc """
  The configuration sections of /settings (`:user`, writes the user layer file) and /t/:tid/settings
  (`:topic`, appends `config.set` events): the components that list `PoliankaWeb.ConfigRows` and the
  `on_mount` hook that handles their "config" form event. A blank value removes the key (back to the layer
  below).
  """
  use Phoenix.Component
  alias PoliankaWeb.ConfigRows

  def on_mount(kind, _params, _session, socket) when kind in [:user, :topic] do
    {:cont, Phoenix.LiveView.attach_hook(socket, :config, :handle_event, &event(kind, &1, &2, &3))}
  end

  defp event(kind, "config", %{"key" => k, "value" => v}, s) do
    msg =
      with {:ok, key} <- known(k),
           {:ok, val} <- if(String.trim(v) == "", do: {:ok, nil}, else: ConfigRows.parse(k, v)),
           :ok <- save(kind, key, val, s) do
        saved(kind, k)
      else
        {:error, m} -> m
      end

    {:halt, s |> assign(:flash_msg, msg) |> refresh(kind)}
  end

  defp event(_kind, _event, _params, s), do: {:cont, s}

  defp known(k) do
    {:ok, String.to_existing_atom(k)}
  rescue
    ArgumentError -> {:error, "#{k}: unknown key"}
  end

  defp save(:user, key, val, _s), do: Polianka.Config.write_user(key, val)
  defp save(:topic, key, val, s), do: Polianka.Config.set(key, val, topic: s.assigns.tid, actor: "web")

  defp saved(:user, k), do: "#{k} saved to the user config."
  defp saved(:topic, k), do: "#{k} saved for this topic."

  defp refresh(s, :user),
    do: assign(s, config: ConfigRows.grouped(ConfigRows.rows()), config_errors: Polianka.Config.errors())

  defp refresh(s, :topic), do: assign(s, config: ConfigRows.rows(s.assigns.tid))

  attr :groups, :list, required: true
  attr :errors, :map, required: true

  def user(assigns) do
    ~H"""
    <section class="card" id="config"><h2>Configuration</h2>
      <p class="small muted">Every tunable with its effective value and the layer that decides it
        (test, topic, project file, user file, app env, default). Saving writes the user file <code>~/.config/polianka/config.toml</code>;
        a blank value removes the key.</p>
      <p :for={{layer, msgs} <- @errors} class="small" id={"config-invalid-#{layer}"}>The {layer} file is ignored: {Enum.join(msgs, "; ")}</p>
      <details :for={{group, rows} <- @groups} id={"config-#{group}"}>
        <summary>{group} ({length(rows)})</summary>
        <.row :for={r <- rows} r={r}/>
      </details>
    </section>
    """
  end

  attr :rows, :list, required: true

  def topic(assigns) do
    ~H"""
    <section class="card" id="config"><h2>Settings for this topic</h2>
      <p class="small muted">Overrides apply to this topic only. The chip names the layer that decides the value now.</p>
      <.row :for={r <- @rows} r={r}/>
    </section>
    """
  end

  attr :r, :map, required: true

  defp row(assigns) do
    ~H"""
    <div class="small" id={"cfg-#{@r.key}"}>
      <strong>{@r.key}</strong> <span class="chip" data-source={@r.source}>{@r.source}</span>
      <form :if={@r.editable} phx-submit="config"><input type="hidden" name="key" value={@r.key}/>
        <input name="value" value={@r.value} aria-label={@r.key}/> <button class="btn">Save</button></form>
      <code :if={!@r.editable}>{@r.value}</code>
      <span class="muted">{@r.doc}</span>
    </div>
    """
  end
end
