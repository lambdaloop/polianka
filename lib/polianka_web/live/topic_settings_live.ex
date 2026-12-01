defmodule PoliankaWeb.TopicSettingsLive do
  @moduledoc "/t/:tid/settings : topic switches, per-topic models, presence, archive (port of hub topic_settings.html)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  on_mount {PoliankaWeb.ConfigSection, :topic}
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.{ConfigRows, SessionModels}
  alias PoliankaWeb.HomeLive.Pages

  @approval_modes [
    {"manager_all", "Manager decides inside the bounds"},
    {"manager_routine_lili_irreversible", "Manager decides routine jobs, Lili decides publish, upload and delete"},
    {"human_all", "Lili decides every request"}
  ]

  @switches [
    {"auto_approve_starts", "Auto-approve session starts"},
    {"auto_relaunch", "Relaunch crashed sessions automatically"},
    {"llm_ranking", "Rank the ledger with the LLM"},
    {"specs_to_manager", "Manager approves build specs (Lili can undo)"}
  ]

  # switches that are on until the topic turns them off (absent in settings means on)
  @default_on ~w(specs_to_manager)

  @default_classes ~w(access upload publish data_delete)
  @max_hours 24 * 7
  @class_label %{"build_spec" => "spec approval", "action" => "deploy"}

  defp on?(v), do: String.downcase(to_string(v)) in ~w(true 1 on yes)

  @doc "The delegation record a topic_settings patch carries (TS delegation.patch)."
  def delegation_patch(hours, spec, deploy, now \\ DateTime.utc_now()) do
    hours = hours |> max(1) |> min(@max_hours)
    classes = @default_classes ++ if(spec, do: ["build_spec"], else: []) ++ if(deploy, do: ["action"], else: [])

    %{
      "classes" => classes,
      "until" => now |> DateTime.add(hours * 3600) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  @doc "The live delegation (TS delegation.current): nil when never set, stopped or expired."
  def delegation_current(settings, now \\ DateTime.utc_now()) do
    with %{"until" => u} = d <- settings["delegation"],
         {:ok, t, _} <- DateTime.from_iso8601(to_string(u)),
         :gt <- DateTime.compare(t, now) do
      classes = Enum.filter(d["classes"] || @default_classes, &is_binary/1)

      %{
        until: u,
        until_hm: Calendar.strftime(t, "%a %H:%M"),
        extra: for(c <- classes, c not in @default_classes, do: @class_label[c] || c)
      }
    else
      _ -> nil
    end
  end

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)
    {:ok, socket |> assign(tid: tid, flash_msg: nil, page_title: "Topic settings") |> load()}
  end

  defp load(s) do
    s = Pages.assign_read(s, :row, :topic_settings_row, [s.assigns.tid], nil)
    s = Pages.assign_read(s, :grants, :table, [s.assigns.tid, "grants"], [])

    assign(s,
      models: SessionModels.get(s.assigns.tid),
      global: SessionModels.get(nil),
      config: ConfigRows.rows(s.assigns.tid)
    )
  end

  defp switch_on?(set, k) when k in @default_on, do: set[k] != false
  defp switch_on?(set, k), do: set[k] == true

  defp approval_mode(set) do
    case set["approval_mode"] do
      nil -> Polianka.ApprovalMode.default()
      m -> if Polianka.ApprovalMode.valid?(m), do: m, else: "human_all"
    end
  end

  defp settings(nil), do: %{}

  defp settings(r) do
    case r["settings"] do
      %{} = m ->
        m

      b when is_binary(b) ->
        case JSON.decode(b) do
          {:ok, %{} = m} -> m
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  defp say(s, r, ok),
    do:
      s
      |> assign(
        :flash_msg,
        case r do
          {:ok, _} -> ok
          :ok -> ok
          {:error, m} -> Pages.format_err(m)
        end
      )
      |> load()

  @impl true
  def handle_event("toggle", %{"key" => k}, s), do: {:noreply, toggle(s, k)}

  def handle_event("approval_mode", %{"mode" => m}, s), do: {:noreply, save_approval_mode(s, m)}

  def handle_event("models", params, s) do
    r = with {:ok, m} <- SessionModels.parse_form(params), do: SessionModels.put(s.assigns.tid, m)
    {:noreply, say(s, r, "Models for this topic saved.")}
  end

  def handle_event("delegation", %{"stop" => _}, s), do: {:noreply, stop_delegation(s)}

  def handle_event("delegation", %{"hours" => h} = p, s), do: delegate(s, h, p)

  def handle_event("unsup", %{"stop" => pid}, s),
    do: {:noreply, say(s, Pages.action(:revoke_policy, [pid, [topic: s.assigns.tid]]), "Unsupervised actions stopped.")}

  def handle_event("unsup", %{"when" => w}, s) when w in ~w(24h 7d topic), do: {:noreply, allow_all(s, w)}

  def handle_event("roots", %{"remove" => p}, s), do: {:noreply, remove_root(s, p)}

  def handle_event("roots", %{"path" => p}, s), do: add_root(s, p)

  def handle_event("revoke", %{"kind" => "root", "id" => p}, s), do: handle_event("roots", %{"remove" => p}, s)
  def handle_event("revoke", %{"kind" => "grant", "id" => pid}, s), do: handle_event("unsup", %{"stop" => pid}, s)
  def handle_event("revoke", %{"kind" => "delegation"}, s), do: handle_event("delegation", %{"stop" => "1"}, s)

  def handle_event("presence", %{"state" => st}, s),
    do:
      {:noreply,
       say(s, Pages.action(:set_presence, [s.assigns.tid, st, [idem_key: Pages.idem_key()]]), "Presence: #{st}.")}

  def handle_event("archive", _, s),
    do: {:noreply, say(s, Pages.action(:archive_topic, [s.assigns.tid, []]), "Archived.")}

  def handle_event("unarchive", _, s),
    do: {:noreply, say(s, Pages.action(:unarchive_topic, [s.assigns.tid, []]), "Restored.")}

  defp toggle(s, k) do
    on = switch_on?(settings(s.assigns.row), k)
    say(s, Pages.action(:topic_settings, [s.assigns.tid, %{k => not on}, [idem_key: Pages.idem_key()]]), "Saved.")
  end

  defp save_approval_mode(s, m),
    do:
      say(
        s,
        Pages.action(:topic_settings, [s.assigns.tid, %{"approval_mode" => m}, [idem_key: Pages.idem_key()]]),
        "Access approval saved."
      )

  defp stop_delegation(s),
    do: say(s, Pages.action(:set_delegation, [s.assigns.tid, nil, [idem_key: Pages.idem_key()]]), "Delegation stopped.")

  defp allow_all(s, w) do
    say(
      s,
      Pages.action(:allow_all_actions, [s.assigns.tid, "topic", [idem_key: Pages.idem_key()]]),
      "The manager runs actions without a tap (#{unsup_label(w)})."
    )
  end

  defp remove_root(s, p) do
    list = Polianka.ProjectRoots.remove(settings(s.assigns.row)["project_roots"], p)

    say(
      s,
      Pages.action(:set_project_roots, [s.assigns.tid, list, [idem_key: Pages.idem_key()]]),
      "Project root removed: #{p}."
    )
  end

  # 59 (TS delegation.py + /api/topics/{tid}/delegation): "Manager decides routine cards" for 1..168 h; spec/deploy opt-in; stop clears
  defp delegate(s, h, p) do
    case Integer.parse(to_string(h)) do
      {n, ""} when n in 1..@max_hours ->
        d = delegation_patch(n, on?(p["spec"]), on?(p["deploy"]))

        {:noreply,
         say(
           s,
           Pages.action(:set_delegation, [s.assigns.tid, d, [idem_key: Pages.idem_key()]]),
           "Manager decides routine cards for #{n} h."
         )}

      _ ->
        {:noreply, assign(s, :flash_msg, "hours must be 1..#{@max_hours}")}
    end
  end

  defp add_root(s, p) do
    at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    case Polianka.ProjectRoots.add(settings(s.assigns.row)["project_roots"], p, at) do
      {:ok, list} ->
        {:noreply,
         say(
           s,
           Pages.action(:set_project_roots, [s.assigns.tid, list, [idem_key: Pages.idem_key()]]),
           "Project root approved: #{String.trim(p)}."
         )}

      {:error, m} ->
        {:noreply, assign(s, :flash_msg, m)}
    end
  end

  defp unsup_label(_), do: "until revoked"

  @doc "Open wildcard `topic_action` grants (the manager may run any action without a tap), newest first, with a readable expiry."
  def unsupervised(rows, _now \\ DateTime.utc_now()) do
    for r <- List.wrap(rows),
        is_map(r),
        to_string(Data.g(r, :state)) == "open",
        to_string(Data.g(r, :d12_class)) in ~w(topic_action project_action),
        "*" in List.wrap((Data.g(r, :scope) || %{})["actions"]),
        into: [] do
      %{
        policy: Data.g(r, :policy_id),
        until: expiry_text(Data.g(r, :expires_at)),
        created_at: to_string(Data.g(r, :created_at))
      }
    end
    |> Enum.sort_by(& &1.created_at, :desc)
  end

  # grants never expire (access design Rule 2): an old grant that still carries expires_at stays in force
  defp expiry_text(_), do: "until revoked"

  @impl true
  def handle_info({:events, _}, s), do: {:noreply, load(s)}
  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def render(assigns) do
    assigns = page_assigns(assigns)

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div id="topic-settings">
      <div class="page-head"><div><h1>Settings · {@row && (@row["title"] || @row["name"])}</h1>
        <div class="sub">How this topic runs.</div></div></div>
      <p :if={assigns[:load_error]} class="banner small" id="load-error">{assigns[:load_error]}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>

      <.switches_card switches={@switches} set={@set} />
      <.access_card access_rows={@access_rows} approval_mode={@approval_mode} approval_modes={@approval_modes} />
      <.delegation_card dg={@dg} />
      <.unsup_card unsup={@unsup} />
      <.roots_card roots={@roots} root_hints={@root_hints} />
      <.presence_card row={@row} />
      <.models_form models={@models} global={@global}/>

      <PoliankaWeb.ConfigSection.topic rows={@config}/>

      <section class="card" id="archive">
        <button :if={!(@row && @row["archived"] in [1, true])} class="btn" phx-click="archive" data-confirm="Archive this topic?" id="archive-btn">Archive topic</button>
        <button :if={@row && @row["archived"] in [1, true]} class="btn" phx-click="unarchive" id="unarchive-btn">Restore topic</button>
      </section>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  defp page_assigns(assigns) do
    set = settings(assigns.row)

    assign(assigns,
      set: set,
      switches: @switches,
      dg: delegation_current(set),
      unsup: unsupervised(assigns[:grants]),
      access_rows: Polianka.Access.Table.rows(set, assigns[:grants]),
      approval_mode: approval_mode(set),
      approval_modes: @approval_modes,
      roots: Polianka.ProjectRoots.paths(set),
      root_hints:
        Polianka.ProjectRoots.suggestion(
          Data.g(assigns.row || %{}, :name),
          Data.g(assigns.row || %{}, :folder)
        ) --
          Polianka.ProjectRoots.paths(set)
    )
  end

  attr :models, :map, required: true
  attr :global, :map, required: true

  defp models_form(assigns) do
    ~H"""
    <section class="card" id="models"><h2>Models for new sessions here</h2>
      <form phx-submit="models" id="models-form">
        <div :for={m <- SessionModels.modes()} class="small">
          <label>{Polianka.Settings.preset_label(m)}</label>
          <input name={"model_#{m}"} value={get_in(@models, [m, "model"])} placeholder={get_in(@global, [m, "model"]) || "default"}/>
          <select name={"thinking_#{m}"}>
            <option value="">thinking: default</option>
            <option :for={t <- SessionModels.thinking_levels()} value={t} selected={get_in(@models, [m, "thinking"]) == t}>{t}</option>
          </select>
        </div>
        <button class="btn">Save</button>
      </form>
    </section>
    """
  end

  attr :switches, :any, default: nil
  attr :set, :any, default: nil

  defp switches_card(assigns) do
    ~H"""
    <section class="card" id="switches">
      <div :for={{k, label} <- @switches} class="small">
        <button class="btn" phx-click="toggle" phx-value-key={k} id={"sw-#{k}"}>{if switch_on?(@set, k), do: "On", else: "Off"}</button> {label}
      </div>
    </section>
    """
  end

  attr :access_rows, :any, default: nil
  attr :approval_mode, :string, default: "manager_all"
  attr :approval_modes, :list, default: []

  defp access_card(assigns) do
    ~H"""
    <section class="card access-sec" id="access"><h2>Access for this topic</h2>
      <p class="small muted">Everything allowed here, until you revoke it. The topic manager approves session requests inside it without asking you; sessions do not get it automatically.</p>
      <form id="approval-mode-form" class="small" phx-change="approval_mode">
        <label for="approval-mode">Access approval</label>
        <select id="approval-mode" name="mode">
          <option :for={{m, label} <- @approval_modes} value={m} selected={m == @approval_mode}>{label}</option>
        </select>
      </form>
      <ul id="access-list">
        <li :for={r <- @access_rows} class="small access-row" id={"access-" <> to_string(r.kind) <> "-" <> Integer.to_string(:erlang.phash2(r.revoke || r.what))}>
          <span class="chip">{r.class}</span> <code>{r.what}</code>
          <span class="muted">by {r.by}<span :if={r.until}>, until {r.until}</span></span>
          <button type="button" class="btn sm ghost" phx-click="revoke" phx-value-kind={r.kind} phx-value-id={r.revoke}>Revoke</button>
        </li>
        <li :if={@access_rows == []} class="small muted">Nothing granted yet. The first Start card sets the bounds.</li>
      </ul>
    </section>
    """
  end

  attr :dg, :any, default: nil

  defp delegation_card(assigns) do
    ~H"""
    <section class="card deleg-sec" id="delegation"><h2>Manager decides routine cards</h2>
      <p class="small dg-state" id="dg-state">
        <b :if={@dg}>On until <time datetime={@dg.until}>{@dg.until_hm}</time></b><span :if={@dg && @dg.extra != []}> · also {Enum.join(@dg.extra, ", ")}</span>
        <button :if={@dg} type="button" class="btn sm ghost" phx-click="delegation" phx-value-stop="1" id="dg-stop">Stop</button>
        <b :if={!@dg}>Off</b>
      </p>
      <form phx-submit="delegation" id="dg-form">
        <label class="small"><input type="checkbox" name="spec" value="on"/> also spec approval</label>
        <label class="small"><input type="checkbox" name="deploy" value="on"/> also deploy</label>
        <button class="btn sm" name="hours" value="24" id="dg-24">24 h</button>
        <button class="btn sm" name="hours" value="72" id="dg-72">3 days</button>
      </form>
      <p class="small muted">The manager answers access within the template and the task's paths, uploads to hosts the session used and deletes in its own folder. Never deploy or always-allow unless ticked. Build spec approval follows the switch above.</p>
    </section>
    """
  end

  attr :unsup, :any, default: nil

  defp unsup_card(assigns) do
    ~H"""
    <section class="card unsup-sec" id="unsup"><h2>Manager runs actions without a tap</h2>
      <p class="small unsup-state" id="unsup-state">
        <span :for={u <- @unsup} class="chip unsup-chip" id={"unsup-" <> to_string(u.policy)}>
          <b>Any action runs without a tap, {u.until}</b>
          <button type="button" class="btn sm ghost" phx-click="unsup" phx-value-stop={u.policy} id={"unsup-stop-" <> to_string(u.policy)}>Revoke</button>
        </span>
        <b :if={@unsup == []}>Off: every action waits for your tap</b>
      </p>
      <button class="btn sm" phx-click="unsup" phx-value-when="topic" id="unsup-topic">Allow for this topic</button>
      <p class="small muted">The manager runs deploys and the other declared actions at once, no card. Each run is still health-checked and rolls back on failure, is logged with Undo, and shows in the feed. Only you can turn this on.</p>
    </section>
    """
  end

  attr :roots, :any, default: nil
  attr :root_hints, :any, default: nil

  defp roots_card(assigns) do
    ~H"""
    <section class="card roots-sec" id="roots"><h2>Project roots</h2>
      <p class="small">Inside these folders the manager (or the hub, at once) approves routine write and commit requests. Push, publish, uploads, data deletes, network, live services and actions without a grant stay yours.</p>
      <ul id="roots-list">
        <li :for={p <- @roots} class="small root-row">{p}
          <button type="button" class="btn sm ghost" phx-click="roots" phx-value-remove={p} id={"root-rm-" <> Integer.to_string(:erlang.phash2(p))}>Remove</button></li>
      </ul>
      <button :for={p <- @root_hints} type="button" class="btn sm" phx-click="roots" phx-value-path={p} id={"root-add-" <> Integer.to_string(:erlang.phash2(p))}>Approve {p}</button>
      <form phx-submit="roots" id="roots-form">
        <input type="text" name="path" placeholder="/absolute/path/to/project" />
        <button class="btn sm" id="roots-add">Approve root</button>
      </form>
    </section>
    """
  end

  attr :row, :any, default: nil

  defp presence_card(assigns) do
    ~H"""
    <section class="card" id="presence"><h2>Presence</h2>
      <p class="small">Now: <strong>{(@row && @row["presence"]) || "auto"}</strong></p>
      <button :for={st <- ~w(present away auto)} class="btn" phx-click="presence" phx-value-state={st} id={"presence-#{st}"}>{st}</button>
    </section>
    """
  end
end
