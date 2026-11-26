defmodule Polianka.Capture do
  @moduledoc """
  Correction capture (port of ext/src/capture/index.ts + the overview runtime/wire caller): a
  supervised follower of `EventStore.events_channel()`. A human `input.received` that passes the
  prefilter gets one classifier sub-call (in `Polianka.Tasks`, never in this loop); decisions become
  events on the same topic:

    * append   → `ledger.appended` entry, status "active", by `%{kind: "human", via: "auto_capture"}`
    * propose  → `ledger.appended` entry, status "proposed" (the Ledger projection lists it in the inbox)
    * reaffirm → `ledger.appended` status op "confirm" on the duplicate, by system/auto_capture
    * grant_fyi / write_root_fyi → a `post.created` FYI (grants and write roots are made only by Lili)
    * log      → nothing

  Enabled by `config :polianka, :capture` (the child is only started when true). Options:
  `:deps` (sub-call deps: transport, models), `:store` (EventStore server), `:settings`.
  Remembers the last agent text per node from `turn.ended` (`last_text_excerpt`) as RECENT CONTEXT;
  no boot scan.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain map with the same keys)
  @vsn 1

  defmodule State do
    @moduledoc false
    @enforce_keys [:deps, :store, :settings]
    defstruct [:deps, :store, :settings, :notify, context: %{}, tasks: %{}]
  end

  require Logger

  alias Polianka.Capture.{Classifier, Prefilter}
  alias Polianka.{EventStore, PubSubSafe, Subcall}

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  @impl true
  def init(opts) do
    st = %State{
      deps: Keyword.get(opts, :deps, []),
      store: Keyword.get(opts, :store, EventStore),
      settings: Keyword.get(opts, :settings, %{correction_capture: true}),
      notify: Keyword.get(opts, :notify)
    }

    {:ok, subscribe(st)}
  end

  defp subscribe(st) do
    if PubSubSafe.subscribe(EventStore.events_channel()) != :ok,
      do: Process.send_after(self(), :resubscribe, PubSubSafe.retry_ms())

    st
  end

  @impl true
  def handle_info(:resubscribe, st), do: {:noreply, subscribe(st)}

  def handle_info({:appended, topic, evs}, st) when is_list(evs),
    do: {:noreply, Enum.reduce(evs, st, &on_event(topic, &1, &2))}

  def handle_info({ref, result}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {meta, tasks} = Map.pop(st.tasks, ref)
    if st.notify && meta, do: send(st.notify, {:capture_done, meta, result})
    {:noreply, %{st | tasks: tasks}}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, st) do
    if Map.has_key?(st.tasks, ref), do: Logger.warning("capture task failed: #{inspect(reason)}")
    {:noreply, %{st | tasks: Map.delete(st.tasks, ref)}}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp on_event(_topic, %{"type" => "turn.ended", "node" => n, "payload" => %{"last_text_excerpt" => t}}, st)
       when is_binary(n) and is_binary(t) and t != "",
       do: %{st | context: Map.put(st.context, n, t)}

  defp on_event(topic, %{"type" => "input.received", "payload" => %{} = p} = ev, st) do
    d = Prefilter.should_classify(%{text: p["text"], actor: p["actor"]}, st.settings)

    if d.run do
      node = p["node"] || ev["node"]
      job = %{topic: topic, node: node, text: p["text"], msg_ref: ev["id"], via: p["via"], context: st.context[node]}
      deps = st.deps
      store = st.store
      task = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> run(job, store, deps) end)
      %{st | tasks: Map.put(st.tasks, task.ref, job)}
    else
      st
    end
  end

  defp on_event(_, _, st), do: st

  @doc "Classify one message and append the resulting events. `{:ok, [decision]}` or `{:error, _}`."
  def run(job, store \\ EventStore, deps \\ []) do
    lines = ledger_lines(store, job.topic)
    fold = Polianka.Root.Ledger.fold_lines(lines)

    entries =
      fold
      |> Polianka.Root.Ledger.entries()
      |> Enum.filter(&(&1["status"] == "active" and &1["type"] in ~w(fact policy agreement)))
      |> Enum.map(&%{id: &1["id"], text: &1["text"], type: &1["type"], human: Polianka.Root.Ledger.human_owned?(&1)})

    prompt =
      Classifier.build_prompt(Classifier.template(), %{message: job.text, context: job[:context], entries: entries})

    req = %{
      purpose: "capture",
      system: prompt.system,
      messages: [prompt.user],
      max_tokens: 1200,
      timeout_ms: 20_000,
      model: Keyword.get(deps, :model) || triage_model(deps)
    }

    with {:ok, r} <- Subcall.run(req, deps) do
      parsed = Classifier.parse_output(r.text, entry_ids: Enum.map(entries, & &1.id))
      if parsed.errors != [], do: Logger.info("capture parse: #{Enum.join(parsed.errors, "; ")}")
      decisions = Classifier.decide(parsed.items)
      ts = DateTime.utc_now() |> DateTime.to_iso8601()
      meta = Map.merge(job, %{model: r.model, prompt_hash: prompt.prompt_hash, ts: ts})

      evs = decisions |> Enum.with_index() |> Enum.flat_map(fn {d, i} -> events(d, i, meta) end)
      record(store, job.topic, evs, decisions)
    end
  end

  defp record(_store, _topic, [], decisions), do: {:ok, decisions}

  defp record(store, topic, evs, decisions) do
    case EventStore.append(store, topic, evs) do
      {:ok, _} -> {:ok, decisions}
      err -> err
    end
  end

  defp ledger_lines(store, topic) do
    acc = :ets.new(:capture_lines, [:duplicate_bag, :private])
    i = :counters.new(1, [])

    EventStore.stream(store, topic, fn
      %{"type" => "ledger.appended", "payload" => %{"kind" => k} = p} ->
        :counters.add(i, 1, 1)

        line =
          if k == "entry",
            do: Map.put(p["entry"] || %{}, "kind", "entry"),
            else: Map.put(p["status"] || %{}, "kind", "status")

        :ets.insert(acc, {:counters.get(i, 1), line})

      _ ->
        :ok
    end)

    lines = acc |> :ets.tab2list() |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
    :ets.delete(acc)
    lines
  end

  defp clip(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n) <> "…", else: s)

  @doc false
  def events(%{action: :log}, _i, _m), do: []
  def events(%{action: a} = d, i, m) when a in [:append, :propose], do: entry_events(a, d, i, m)
  def events(%{action: :reaffirm} = d, i, m), do: reaffirm_events(d, i, m)
  def events(%{action: a} = d, i, m) when a in [:grant_fyi, :write_root_fyi], do: fyi_events(a, d, i, m)

  defp entry_events(a, d, i, m) do
    id = "L_cap_" <> key(m, i)
    verbatim = d.item.verbatim |> nonempty(m.text)

    e =
      Classifier.entry_draft(d, %{node: m.node, msg_ref: m.msg_ref, via: m.via, prompt_hash: m.prompt_hash})
      |> Map.merge(%{
        "id" => id,
        "ts" => m.ts,
        "status" => if(a == :append, do: "active", else: "proposed"),
        "by" => %{"kind" => "human", "node" => nil, "via" => "auto_capture"},
        "source" => %{"by" => "human", "node" => m.node, "msg" => nil, "quote" => verbatim},
        "why" => %{
          "summary" => "from Lili's message: \"#{clip(verbatim, 120)}\"",
          "by" => "model",
          "model" => m.model,
          "rule" => "capture",
          "evidence" => [%{"ref" => m.msg_ref}]
        }
      })

    [
      ev(
        m,
        i,
        "ledger.appended",
        %{"kind" => "entry", "entry" => e},
        "#{if a == :propose, do: "proposed ", else: ""}#{e["type"]} #{id}: #{e["text"]}"
      )
    ]
  end

  defp reaffirm_events(d, i, m) do
    s = %{
      "target" => d.item.duplicate_of,
      "op" => "confirm",
      "by" => %{"kind" => "system", "node" => nil, "via" => "auto_capture"},
      "note" => "reaffirmed: #{clip(d.item.verbatim |> nonempty(m.text), 120)}",
      "ts" => m.ts,
      "data" => nil
    }

    [ev(m, i, "ledger.appended", %{"kind" => "status", "status" => s}, "reaffirmed #{d.item.duplicate_of}")]
  end

  defp fyi_events(a, d, i, m) do
    what = if a == :grant_fyi, do: "standing grant", else: "write root"
    take = "You said \"#{clip(d.item.verbatim |> nonempty(m.text), 100)}\" — want a #{what}?"
    pid = "P_cap_" <> key(m, i)

    post = %{
      "id" => pid,
      "node" => m.node,
      "takeaway" => take,
      "text" => d.item.text <> paths(d.item),
      "level" => "fyi",
      "kind" => if(a == :grant_fyi, do: "grant_suggestion", else: "write_root_suggestion"),
      "links" => %{},
      "created_at" => m.ts,
      "attachments" => []
    }

    [ev(m, i, "post.created", %{"post" => post}, take)]
  end

  defp paths(%{paths: [_ | _] = ps}), do: "\npaths: " <> Enum.join(ps, ", ")
  defp paths(_), do: ""

  defp nonempty(s, d) when s in [nil, ""], do: d || ""
  defp nonempty(s, _), do: s

  defp key(m, i), do: :crypto.hash(:sha256, "#{m.msg_ref}|#{i}") |> Base.encode16(case: :lower) |> binary_part(0, 12)

  defp ev(m, i, type, payload, take) do
    %{
      "id" => "cap_" <> key(m, i),
      "type" => type,
      "node" => m.node,
      "ts" => m.ts,
      "received_at" => m.ts,
      "class" => "agent",
      "origin" => "elixir",
      "takeaway" => clip(take, 199),
      "payload" => payload
    }
  end

  defp triage_model(deps) do
    models = Keyword.get(deps, :models) || Polianka.Subcall.Models.available()
    Polianka.Subcall.pick_triage_model(models, nil, Keyword.get(Polianka.Config.get(:subcall), :triage_model))
  end
end
