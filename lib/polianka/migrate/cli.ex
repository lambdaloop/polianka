defmodule Polianka.Migrate.CLI do
  @moduledoc """
  `polianka migrate window|rollback|status|node-setup`, run in the live node through `bin/polianka-migrate`
  (`rpc Polianka.Migrate.CLI.main(b64)`). `run/3` returns `{lines, code}` and never touches the terminal, so the
  tests call it directly; `main/1` prints the lines and a final `@@exit <code>` marker the script turns into the
  exit status.

  Refused (exit 2) from inside a topic: the migration closes every topic, so a run started by a session of one
  would close itself. The check reads the caller's environment and its ancestors (`/proc`). `window` and
  `rollback` also refuse while `migration_window_enabled` is off; `status` and `window --dry-run` always work
  and change nothing.
  """
  alias Polianka.Migrate.{NodeSetup, Preflight, Window}

  @env_markers ~w(POLIANKA_TOPIC POLIANKA_SESSION POLIANKA_JCODE_MANAGER_TOPIC JCODE_SESSION_ID)
  @inside_text "polianka migrate: refused, run it from a plain shell, not from a topic"
  @disabled_text "polianka migrate: migration window is disabled (config migration_window_enabled)"
  @switches [
    dry_run: :boolean,
    wait: :string,
    ignore_tuis: :boolean,
    time_budget: :string,
    resume: :boolean,
    keep: :boolean,
    json: :boolean
  ]

  @doc """
  Entry of `bin/polianka-migrate`: `b64` is JSON `{argv, env, pid, release_dir, pjcode, node_bin}`. The last three name the release the
  script keeps pinned, the checkout's `bin/pjcode` (whose version the preflight reads) and its `bin/polianka-node`
  (which the smoke boots run): the node's own environment has none of them.
  """
  def main(b64) do
    %{"argv" => argv} = req = b64 |> Base.decode64!() |> JSON.decode!()
    {lines, code} = run(argv, req["env"] || %{}, pid: req["pid"], preflight: preflight_opts(req))
    Enum.each(lines, &IO.puts/1)
    IO.puts("@@exit #{code}")
  end

  @doc false
  def preflight_opts(req),
    do:
      for(
        {k, key} <- [release_dir: "release_dir", pjcode: "pjcode", node_bin: "node_bin"],
        v = req[key],
        v not in [nil, ""],
        do: {k, v}
      )

  @doc "Run one command. Options: `pid` (the caller's OS pid), `proc_root`, and anything `Window` takes."
  @spec run([String.t()], map, keyword) :: {[String.t()], non_neg_integer}
  def run(argv, env, opts \\ []) do
    {o, rest, _} = OptionParser.parse(argv, strict: @switches)

    if inside_topic?(env, opts), do: {[@inside_text], 2}, else: command(rest, o, opts)
  end

  defp command(["status"], o, opts), do: status(o, opts)

  defp command(["node-setup"], o, opts),
    do: NodeSetup.run(Keyword.put(opts[:node_setup] || [], :dry_run, o[:dry_run] == true))

  defp command(["window"], o, opts), do: if(o[:dry_run], do: dry_run(opts), else: guarded(fn -> window(o, opts) end))

  defp command(["rollback"], o, opts),
    do: if(o[:dry_run], do: {["rollback: nothing to change (dry run)"], 0}, else: guarded(fn -> rollback(opts) end))

  defp command(_, _o, _opts),
    do:
      {[
         "usage: polianka migrate window [--dry-run] [--wait DUR] [--ignore-tuis] [--time-budget DUR] [--resume] | rollback [--dry-run] | status [--json] | node-setup [--dry-run]"
       ], 2}

  defp guarded(fun),
    do: if(Polianka.Config.get(:migration_window_enabled) == true, do: fun.(), else: {[@disabled_text], 2})

  # -- commands

  defp status(o, opts) do
    st = Window.status(opts)

    lines =
      cond do
        o[:json] ->
          [JSON.encode!(%{"window" => st.window, "tail" => st.tail})]

        st.window == nil ->
          ["no migration window has run"]

        true ->
          ["window #{st.window["epoch"]}: #{st.window["state"]}" <> reason(st.window)] ++
            Enum.map(st.tail, &Polianka.Migrate.Journal.render/1)
      end

    {lines, 0}
  end

  defp reason(%{"reason" => r}), do: " (#{r})"
  defp reason(_), do: ""

  defp dry_run(opts) do
    res = Window.dry_run(wopts([], opts))
    fails = Preflight.lines(res)
    head = "dry run: #{length(res.topics)} topic(s), #{length(fails)} blocking item(s); nothing was changed"
    {[head | fails] ++ Enum.map(Preflight.notes(res), &("note: " <> &1)), if(res.ok?, do: 0, else: 1)}
  end

  defp window(o, opts) do
    wo = wopts(o, opts)
    result = if o[:resume], do: Window.resume(wo), else: Window.run(wo)

    case result do
      {:ok, s} ->
        {["window #{s.epoch} #{s.state}: #{map_size(s.topics)} topic(s) in #{div(s.window_ms, 1000)} s"], 0}

      {:error, {:preflight, lines}} ->
        {["preflight failed:" | lines], 1}

      {:error, {:window_open, st}} ->
        {["a window is open (state #{st}): run `polianka migrate window --resume` or `polianka migrate rollback`"], 1}

      {:error, reason} ->
        {["window aborted: #{inspect(reason)}"], 1}
    end
  end

  defp rollback(opts) do
    case Window.rollback(wopts([], opts)) do
      :ok -> {["rolled back: the window is closed and the hub is thawed"], 0}
      {:error, reason} -> {["rollback failed: #{inspect(reason)}"], 1}
    end
  end

  defp wopts(o, opts) do
    pre = Keyword.merge(opts[:preflight] || [], ignore_tuis: o[:ignore_tuis] == true)

    opts
    |> Keyword.put(:preflight, pre)
    |> Keyword.put(:wait_ms, o[:wait] && duration_ms(o[:wait]))
    |> Keyword.put(:time_budget_ms, o[:time_budget] && duration_ms(o[:time_budget]))
    |> Keyword.put(:keep, o[:keep] == true)
  end

  @doc "A duration such as 90, 30s, 10m or 2h in milliseconds."
  def duration_ms(text) do
    case Integer.parse(to_string(text)) do
      {n, "m"} -> n * 60_000
      {n, "h"} -> n * 3_600_000
      {n, u} when u in ["", "s"] -> n * 1000
      _ -> 0
    end
  end

  # -- refusal inside a topic

  @doc "Does the caller's environment or any ancestor process say it runs inside a topic?"
  def inside_topic?(env, opts \\ []) do
    Enum.any?(@env_markers, &present?(env[&1])) or ancestors(opts[:pid], opts[:proc_root] || "/proc", 0)
  end

  defp present?(v), do: is_binary(v) and v != ""

  defp ancestors(nil, _root, _depth), do: false
  defp ancestors(_pid, _root, depth) when depth > 40, do: false

  defp ancestors(pid, root, depth) do
    pid = to_string(pid)

    cond do
      pid in ["", "0", "1"] -> false
      marker_env?(root, pid) or topic_process?(root, pid) -> true
      true -> ancestors(parent(root, pid), root, depth + 1)
    end
  end

  defp marker_env?(root, pid) do
    case File.read(Path.join([root, pid, "environ"])) do
      {:ok, bin} -> bin |> String.split(<<0>>, trim: true) |> Enum.any?(&marker_line?/1)
      _ -> false
    end
  end

  defp marker_line?(line) do
    case String.split(line, "=", parts: 2) do
      [k, v] -> k in @env_markers and v != ""
      _ -> false
    end
  end

  defp topic_process?(root, pid) do
    case File.read(Path.join([root, pid, "cmdline"])) do
      {:ok, bin} ->
        bin |> String.split(<<0>>, parts: 2) |> hd() |> Path.basename() |> then(&(&1 in ["jcode", "polianka-node"]))

      _ ->
        false
    end
  end

  defp parent(root, pid) do
    with {:ok, stat} <- File.read(Path.join([root, pid, "stat"])),
         [_, rest] <- String.split(stat, ") ", parts: 2),
         [_state, ppid | _] <- String.split(rest) do
      ppid
    else
      _ -> nil
    end
  end
end
