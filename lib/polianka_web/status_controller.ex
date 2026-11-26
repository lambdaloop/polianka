defmodule PoliankaWeb.StatusController do
  @moduledoc "Plain status page until the LiveView hub lands (phase 3)."
  use Phoenix.Controller, formats: [:html]

  @phases [
    {"Stage 0", "TS stopgaps in polianka/ (deployed ca5321c)", :done},
    {"Stage 1", "Spike, spec section 12 steps 1-6", :done},
    {"Phase 0", "Skeleton, core/edge roles, protocol codegen, release", :done},
    {"Phase 1", "Event store, importer, topics, export view", :doing},
    {"Phase 2", "Sessions, edge link, worktrees, build slots, jcode changes", :todo},
    {"Phase 3", "LiveView hub (parity with :8442)", :todo},
    {"Phase 4", "pi client, telemetry", :todo}
  ]

  def index(conn, _params) do
    h = Polianka.Health.report()

    rows =
      for {k, v} <- Enum.sort(h), do: "<tr><td>#{k}</td><td>#{esc(inspect_v(v))}</td></tr>"

    phases =
      for {p, what, s} <- @phases,
          do: "<tr class=#{s}><td>#{mark(s)}</td><td>#{p}</td><td>#{esc(what)}</td></tr>"

    html(conn, """
    <!doctype html><html><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>polianka-elixir</title>
    <style>
      body{font-family:system-ui,sans-serif;max-width:46rem;margin:1.5rem auto;padding:0 1rem;color:#222}
      h1{font-size:1.3rem} table{border-collapse:collapse;width:100%;margin:.6rem 0 1.4rem}
      td{border-bottom:1px solid #eee;padding:.35rem .5rem;vertical-align:top}
      tr.done td{color:#2a7a2a} tr.doing td{font-weight:600} tr.todo td{color:#888}
      .note{color:#666;font-size:.9rem}
    </style></head><body>
    <h1>polianka-elixir</h1>
    <p class="note">The Elixir rewrite, running side by side with the live hub. The hub UI comes in phase 3; until then this page shows progress and health.</p>
    <table>#{Enum.join(phases)}</table>
    <h1>Health</h1>
    <table>#{Enum.join(rows)}</table>
    <p class="note">JSON: <a href="/health">/health</a></p>
    </body></html>
    """)
  end

  defp mark(:done), do: "✓"
  defp mark(:doing), do: "▶"
  defp mark(:todo), do: "·"

  @doc false
  def inspect_v(v) when is_binary(v), do: v
  def inspect_v(nil), do: ""
  def inspect_v(v) when is_atom(v) or is_number(v), do: to_string(v)

  def inspect_v(v) when is_map(v) and not is_struct(v) do
    Enum.map_join(Enum.sort_by(v, &to_string(elem(&1, 0))), "; ", fn {k, x} -> "#{k}: #{nested(x)}" end)
  end

  def inspect_v(v) when is_list(v), do: Enum.map_join(v, ", ", &nested/1)
  def inspect_v(v), do: inspect(v)

  defp nested(v) when is_map(v) and not is_struct(v), do: "{" <> inspect_v(v) <> "}"
  defp nested(v) when is_list(v), do: "[" <> inspect_v(v) <> "]"
  defp nested(v), do: inspect_v(v)

  defp esc(s), do: s |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
