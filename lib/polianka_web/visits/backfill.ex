defmodule PoliankaWeb.Visits.Backfill do
  @moduledoc """
  Fills the visit history from before it was kept, out of the service journal.

  Every visible ping is logged as `Parameters: %{"nid" => .., "view" => .., "visible" => true}` (debug
  log, one line per ping, second-resolution timestamp). The pings are folded through the same
  `PoliankaWeb.Visits.step/4` rule the live recording uses, so back-filled and live visits look alike.

  Run once on the live node, after the visits release is in place:

      var/releases/current/bin/polianka rpc 'PoliankaWeb.Visits.Backfill.run()'

  It only writes visits that start before the first live visit (the cut-off is remembered, so a second
  run replaces its own earlier output instead of doubling it) and never touches anything later.
  """

  alias PoliankaWeb.Visits

  @ping ~r/^(\S+)\s.*Parameters: %\{"nid" => "([^"]+)", "view" => "[^"]*", "visible" => (true|false)\}/
  @cmd "journalctl --user -u polianka-elixir --no-pager -o short-iso | grep -a 'Parameters: %{\"nid\" => .*\"visible\" =>'"
  @cut_key "visits_backfill:before"

  @doc "Pings `{unix, nid, visible?}` in the order given, from journal lines in `short-iso` form."
  def parse(lines) do
    for line <- lines, [_, ts, nid, vis] <- [Regex.run(@ping, line)], t = unix(ts), do: {t, nid, vis == "true"}
  end

  @doc "Fold pings into visits `[[start, secs, nid]]` the way live recording does, keeping starts before `before`."
  def visits(pings, before \\ 4_102_444_800) do
    pings
    |> Enum.filter(fn {t, _, _} -> t < before end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce([], fn {t, nid, vis}, acc ->
      case Visits.step(List.first(acc), nid, vis, t) do
        {nil, _} -> acc
        {v, true} -> [v | acc]
        {v, false} -> [v | tl(acc)]
      end
    end)
    |> Enum.reverse()
  end

  @doc """
  Read the journal and store the visits. Options: `:lines` (journal lines, for tests), `:before` (cut-off
  unix seconds, default: the remembered one, else the first live visit). Returns `{:ok, %{visits: n, days: n, before: t}}`.
  """
  def run(opts \\ []) do
    lines = opts[:lines] || journal()
    before = opts[:before] || cutoff()
    list = lines |> parse() |> visits(before)
    Visits.put_before(list, before)

    {:ok,
     %{visits: length(list), days: list |> Enum.map(&Visits.day_of(hd(&1))) |> Enum.uniq() |> length(), before: before}}
  end

  defp cutoff do
    store = Polianka.Topic.store()

    case store.meta_get(Polianka.Topic.store_name(), @cut_key) do
      {:ok, v} when is_binary(v) ->
        String.to_integer(v)

      _ ->
        t =
          case Visits.all() do
            [[s | _] | _] -> s
            _ -> System.os_time(:second)
          end

        store.meta_put(Polianka.Topic.store_name(), @cut_key, Integer.to_string(t))
        t
    end
  end

  defp journal do
    case System.cmd("sh", ["-c", @cmd], stderr_to_stdout: true) do
      {out, _} -> String.split(out, "\n", trim: true)
    end
  end

  defp unix(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> DateTime.to_unix(dt)
      _ -> nil
    end
  end
end
