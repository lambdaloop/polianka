defmodule PoliankaWeb.SessionLive.Panels do
  @moduledoc """
  Function-component panels of the session page: the manager's header ops, the in-flight partial,
  the command queue and the composer.
  """
  use Phoenix.Component
  alias PoliankaWeb.SessionLive.{Header, Model}
  import PoliankaWeb.Components.Data, only: [g: 2]
  import PoliankaWeb.SessionLive.Components, only: [composer_status: 1, composer_mode: 1, ask_card: 1, start_row: 1]

  attr :tid, :string, default: nil

  def hdr_ops(assigns) do
    ~H"""
    <div class="hdr-ops row">
      <button class="btn sm ghost" phx-click="topic_op" phx-value-op="pause_all">⏸ Pause all</button>
      <button class="btn sm ghost" phx-click="topic_op" phx-value-op="resume_all">▶ Resume all</button>
      <button class="btn sm danger" phx-click="topic_op" phx-value-op="stop_all" data-confirm="Stop every working session?">■ Stop all</button>
      <button class="btn sm ghost" phx-click="topic_op" phx-value-op="hold">✋ Hold</button>
      <a class="btn sm ghost" id="topic-settings-link" href={"/t/#{@tid}/settings"}>⚙ Settings</a>
      <details class="unsup-menu" id="unsup-menu" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
        <summary class="btn sm ghost">🔑 Manager may run actions without asking ▾</summary>
        <div class="row">
          <button class="btn sm" id="unsup-hdr-24h" phx-click="unsup_grant" phx-value-when="24h">24 h</button>
          <button class="btn sm" id="unsup-hdr-7d" phx-click="unsup_grant" phx-value-when="7d">7 d</button>
          <button class="btn sm" id="unsup-hdr-topic" phx-click="unsup_grant" phx-value-when="topic">Until revoked</button>
          <a class="btn sm ghost" href={"/t/#{@tid}/settings#unsup"}>Status / Revoke</a>
        </div>
      </details>
    </div>
    """
  end

  attr :nid, :string, required: true
  attr :live, :any, default: nil
  attr :stalled, :any, default: false
  attr :rows, :any, default: []

  def partial(assigns) do
    ~H"""
    <div id={"live-#{@nid}"} class={["partial", @stalled && "stalled"]} hidden={is_nil(@live)} data-live={@live}>
      <div class="entry assistant streaming" style="white-space:pre-wrap"><span id={"livec-#{@nid}"} phx-update="stream"><span :for={{id, c} <- @rows} id={id}>{c.t}</span></span></div>
      <p :if={@stalled} class="tiny muted stall" role="status">⚠ No new text for a while: the stream may have stalled (it resumes or reloads on its own).</p>
    </div>
    """
  end

  attr :nid, :string, required: true
  attr :cmds, :list, default: []

  def cmdq(assigns) do
    ~H"""
    <ul :if={@cmds != []} id={"cmdq-#{@nid}"} class="cmdq tiny muted" aria-label="Command queue">
      <li :for={c <- @cmds} id={"cmd-#{c["id"]}"} class={"cmd-#{c["status"]}"}>
        <span class="chip">{c["op"]}</span> <span>{c["status"]}</span>
      </li>
    </ul>
    """
  end

  attr :s, :map, required: true
  attr :nid, :string, required: true
  attr :root, :boolean, default: false
  attr :mp, :any, default: nil
  attr :read, :any, default: nil
  attr :actions, :any, default: nil
  attr :pending, :any, default: nil
  attr :send_error, :any, default: nil
  attr :stopping, :boolean, default: false

  def composer(assigns) do
    ~H"""
    <div class="composer">
      <form id={"composer-#{@nid}"} phx-submit="send" phx-hook="Draft" data-draft={"draft:#{@nid}"}>
        <input type="hidden" name="idem" value="" data-idem />
        <.composer_status s={@s} queued={Model.queued(@pending)} />
        <div class="box">
          <label class="sr-only" for={"msg-#{@nid}"}>Message {g(@s, :name)}</label>
          <textarea id={"msg-#{@nid}"} name="text" rows="1" phx-update="ignore" data-submit data-grow
            placeholder={if @root, do: "Tell the manager what you need…", else: "Message #{g(@s, :name)}…"}></textarea>
          <div class="bar">
            <%!-- L3b slot: model + thinking picker --%>
            <.live_component :if={@mp} module={@mp} id={"mp-#{@nid}"} form={"mpf-#{@nid}"} node={@s} read={@read} actions={@actions} />
            <span :if={!@mp} class="chip model" id={"msum-#{@nid}"}><span class="mfull">{Model.model_label(@s)} ▾</span></span>
            <label class="attach" title="attach files or images"><PoliankaWeb.Sidebar.icon name="clip" /><span class="hide-phone">Attach</span><input type="file" multiple hidden data-attach /></label><span class="attached" id={"attached-#{@nid}"} phx-update="ignore"></span>
            <Header.ctx_usage s={@s} nid={@nid} />
            <.composer_mode s={@s} stopping={@stopping} />
          </div>
        </div>
        <p :if={@send_error} class="banner danger small" id={"senderr-#{@nid}"} phx-click="dismiss_error">{@send_error}</p>
      </form>
      <%!-- the model picker's own form: outside the composer form (forms can't nest) --%>
      <PoliankaWeb.Controls.ModelPicker.form_shell :if={@mp} id={"mpf-#{@nid}"} target={"#mp-#{@nid}"} />
    </div>
    """
  end

  # the derived assigns every panel reads (computed once per render)
  def view_assigns(assigns) do
    assign(assigns,
      s: assigns.node,
      tid: Model.topic_id(assigns.node),
      tname: assigns[:tname] || Model.topic_name(assigns.node),
      mp: Model.controls_mod(PoliankaWeb.Controls.ModelPicker),
      sm: Model.controls_mod(PoliankaWeb.Controls.SessionMenu),
      read: PoliankaWeb.Components.Data.read_mod(),
      actions: PoliankaWeb.Components.Data.actions_mod(),
      root: Model.truthy(g(assigns.node, :is_root))
    )
  end

  # L3b slot: session menu (resume / kill / reopen / complete)
  def smenu(assigns) do
    ~H"""
    <.live_component module={@sm} id="smenu" node={Map.merge(%{"topic" => @tid, "topic_name" => @tname}, Map.new(@s, fn {k, v} -> {to_string(k), v} end))} show={true}
      actions={@actions} notify={self()} on_close={Phoenix.LiveView.JS.push("menu")} />
    """
  end

  def older(assigns) do
    ~H"""
    <div class="tx-more" style="text-align:center">
      <button class="btn sm ghost" phx-click="load_older" data-load-older>Load earlier messages</button>
    </div>
    """
  end

  def asks(assigns) do
    ~H"""
    <div id={"asks-#{@nid}"} class="needs node-needs">
      <.ask_card :for={a <- @asks} a={a} />
    </div>
    """
  end

  # after the transcript: the Start row, the dead-render step fold and the empty state
  def tail(assigns) do
    ~H"""
    <.start_row s={@s} nid={@nid} />
    <%!-- dead render only: fold the step runs right after the transcript, before the first paint --%>
    <script :if={@dead}><%= Phoenix.HTML.raw(PoliankaWeb.Layouts.stepfold_js()) %></script>
    <div :if={@empty} class="empty tx-empty" style="margin:var(--s4) 0">
      <div class="em-ico">💬</div><div class="em-title">No messages yet</div>
      <p>The conversation will appear here once the workstation sends it.</p>
    </div>
    """
  end
end
