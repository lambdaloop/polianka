defmodule PoliankaWeb.Components.SpecCard do
  @moduledoc """
  The full build-spec approval card in a popup (`irreversible_class: "build_spec"` asks).

  Opened like the Start card (`priv/static/start_card.js`, `[data-pop]` -> `GET /frag/spec/:aid`):
  the spec summary from `gate.card` (goal, changes, done when, out of scope, files, budget) plus the
  whole spec text read from the topic folder, and Approve / Reject buttons that answer the ask.
  """
  use Phoenix.Component
  alias PoliankaWeb.Read

  @max 200_000

  @doc "A build-spec ask?"
  def spec?(a) when is_map(a) do
    to_string(a["irreversible_class"] || a[:irreversible_class]) == "build_spec" or
      get_in(jdec(a["gate"] || a[:gate]) || %{}, ["module"]) == "spec"
  end

  def spec?(_), do: false

  @doc "Ask `aid` (via `node:` or `topic:`) as a popup view map."
  def load(aid, opts) do
    with {:ok, ask} <- Read.ask(aid, opts) do
      if spec?(ask) do
        tid = ask["topic"] || opts[:topic]

        folder =
          with true <- is_binary(tid),
               {:ok, %{topic: t}} <- Read.topic(tid, slim: true),
               do: t["folder"],
               else: (_ -> nil)

        author = with {:ok, s} <- Read.node(ask["node"]), do: s["name"], else: (_ -> nil)
        {:ok, view(ask, folder: folder, author: author)}
      else
        {:error, :not_spec}
      end
    end
  end

  @doc "View map. opts: `folder:` (topic folder, for the spec text), `author:` (builder name), `text:` (spec text, tests)."
  def view(ask, opts \\ []) do
    gate = jdec(ask["gate"]) || %{}
    card = gate["card"] || %{}
    rel = gate["spec_path"] || card["path"]
    text = Keyword.get_lazy(opts, :text, fn -> read_spec(opts[:folder], rel) end)

    %{
      id: to_string(ask["id"]),
      node: ask["node"],
      topic: ask["topic"],
      status: to_string(ask["status"] || "open"),
      takeaway: ask["takeaway"],
      title: card["title"] || ask["takeaway"],
      author: opts[:author] || ask["node"],
      href: "/n/#{ask["node"]}",
      path: rel,
      sha: (gate["spec_sha"] || card["sha"] || "") |> to_string() |> String.slice(0, 12),
      revise: gate["revise"] == true or card["revise"] == true,
      goal: card["goal"],
      phases: card["phases"] || [],
      done_when: card["done_when"] || [],
      done_kind: card["done_kind"] || "done",
      out_of_scope: card["out_of_scope"] || [],
      files: card["files"] || [],
      budget: card["budget"],
      policy: card["policy"],
      delta: card["delta"],
      body: if(text in [nil, ""], do: to_string(jdec(ask["body"]) || ask["body"] || ""), else: nil),
      text: text && strip_front(text),
      options:
        (jdec(ask["options"]) || [])
        |> Enum.map(fn
          o when is_map(o) -> %{id: o["id"], label: o["label"] || o["id"], consequence: o["consequence"]}
          o -> %{id: to_string(o), label: to_string(o), consequence: nil}
        end)
        |> Enum.reject(&(&1.id == "edit"))
    }
  end

  @doc "The spec text at `folder/rel`, only under dev/specs/ and at most #{@max} bytes; nil otherwise."
  def read_spec(folder, rel) when is_binary(folder) and is_binary(rel) do
    if String.starts_with?(rel, "dev/") and not String.contains?(rel, "..") and String.ends_with?(rel, ".md") do
      case File.open(Path.join(folder, rel), [:read, :binary]) do
        {:ok, io} ->
          d = IO.binread(io, @max)
          File.close(io)
          if is_binary(d) and String.valid?(d), do: d

        _ ->
          nil
      end
    end
  end

  def read_spec(_, _), do: nil

  @doc "One line for a spec delta: the first added line (else removed) plus the line counts."
  def delta_line(d) when is_map(d) do
    a = d["added"] || []
    r = d["removed"] || []
    first = Enum.find(a ++ r, &(String.trim(to_string(&1)) not in ["", "-", "*"]))
    first = first && first |> to_string() |> String.trim() |> String.trim_leading("- ") |> String.slice(0, 120)
    counts = "+#{length(a)} −#{length(r)} lines"
    if first, do: "#{first} (#{counts})", else: counts
  end

  def delta_line(_), do: ""

  defp strip_front(t), do: Regex.replace(~r/\A---\n.*?\n---\n/s, t, "")

  defp jdec(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, v} -> v
      _ -> s
    end
  end

  defp jdec(v), do: v

  attr :v, :map, required: true

  @doc "The popup body: summary, the whole spec, Approve / Reject."
  def popup(assigns) do
    ~H"""
    <div class="sc-pop spec-pop pcard" data-start-card={@v.id} data-node={@v.node} data-topic={@v.topic}
      data-answer={"/frag/spec/#{@v.id}/answer"}>
      <div class="acc-head">
        <span class="acc-icon" aria-hidden="true">📐</span>
        <span class="spec-k">{if @v.revise, do: "Spec change", else: "Build spec"}</span>
        <a class="acc-name" href={@v.href}>{@v.author}</a>
        <button type="button" class="sc-x" data-sc-close aria-label="Close" title="Close (Esc)">✕</button>
      </div>
      <div class="pc-title">{@v.title}</div>
      <div :if={@v.path} class="small muted spec-path"><span class="mono">{@v.path}</span><span :if={@v.sha != ""}> · sha {@v.sha}</span></div>
      <p :if={@v.goal} class="spec-goal">{@v.goal}</p>
      <div :if={@v.delta} class="pc-sum" data-pc-sum><b>Changed since you approved it:</b> {delta_line(@v.delta)}</div>
      <.sections v={@v} />
      <details :if={@v.delta} class="pdiff spec-delta" data-pdiff phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
        <summary>Exact diff since approval</summary>
        <div class="pdf"><div :for={l <- @v.delta["removed"] || []} class="dm"><span class="pm">−</span>{l}</div><div :for={l <- @v.delta["added"] || []} class="dp"><span class="pm">+</span>{l}</div></div>
      </details>
      <details :if={@v.text} class="spec-full" open={@v.phases == [] and @v.goal in [nil, ""]}>
        <summary>The whole spec</summary>
        <div class="md spec-md">{PoliankaWeb.SessionLive.Md.html(@v.text)}</div>
      </details>
      <div :if={@v.body} class="md spec-md">{PoliankaWeb.SessionLive.Md.html(@v.body)}</div>
      <div :if={@v.status == "open"} class="sc-acts row">
        <button :for={o <- @v.options} type="button" class={"btn sc-#{o.id}#{if o.id == "approve", do: " primary"}"}
          data-sc-answer={o.id} title={o.consequence}>{o.label}</button>
        <span class="sc-msg small muted" data-sc-msg role="status">Approve with edits: answer in the card.</span>
      </div>
      <div :if={@v.status != "open"} class="small muted sc-closed">This card is {@v.status}.</div>
    </div>
    """
  end

  attr :v, :map, required: true

  defp sections(assigns) do
    ~H"""
    <div :if={@v.phases != []} class="pa-h">Changes</div>
    <ul :if={@v.phases != []} class="spec-l"><li :for={p <- @v.phases}>{p}</li></ul>
    <div :if={@v.done_when != []} class="pa-h">{if @v.done_kind == "tests", do: "Acceptance tests", else: "Done when"}</div>
    <ul :if={@v.done_when != []} class="pa-check"><li :for={d <- @v.done_when}><span class="pa-box" aria-hidden="true">☐</span><span>{d}</span></li></ul>
    <div :if={@v.out_of_scope != []} class="pa-h">Out of scope</div>
    <ul :if={@v.out_of_scope != []} class="spec-l muted"><li :for={x <- @v.out_of_scope}>{x}</li></ul>
    <details :if={@v.files != []} class="spec-files" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <summary>Files it may change ({length(@v.files)})<span :if={@v.budget}> · budget {@v.budget["lines"]} lines / {@v.budget["files"]} files</span></summary>
      <ul class="mono small"><li :for={f <- @v.files}>{f}</li></ul>
    </details>
    """
  end
end
