defmodule Polianka.Access.Policy do
  @moduledoc """
  Pure access policy: the one network rank table and the comparisons built on it.
  """

  @rank %{"off" => 0, "hub-only" => 1, "on" => 2}

  @doc "Network levels, narrowest first."
  def levels, do: ~w(off hub-only on)

  @doc "Is `n` a known network level?"
  def level?(n), do: Map.has_key?(@rank, n)

  @doc "Rank of a network level; unknown levels rank `default` (0 = narrowest)."
  def rank(n, default \\ 0), do: Map.get(@rank, n, default)

  @doc "The wider of two network settings (nil, off, hub-only, on)."
  def wider(nil, b), do: b
  def wider(a, nil), do: a
  def wider(a, b), do: if(rank(b) > rank(a), do: b, else: a)

  @doc "Does `want` exceed `have`?"
  def wider?(want, have), do: rank(want) > rank(have)

  alias Polianka.Access
  alias Polianka.Access.Record

  @doc """
  The one derivation of effective access: the declared map resolved against `ctx`
  (`:root`, `:cwd`, `:source`) as a `%Record{}`. A manager or root session (`ctx.role in
  ["manager", "root"]`) never writes. `ctx.extra_write` (the session's own folders and worktree dirs,
  writable whatever its access) joins the record's `write` list, so the sandbox bind list and the tool
  gate read the same record.
  """
  def effective(declared, ctx \\ %{}) do
    declared =
      if ctx[:role] in ["manager", "root"],
        do: Map.put(Map.new(declared || %{}, fn {k, v} -> {to_string(k), v} end), "write", false),
        else: declared

    rec = declared |> Access.from_declared(ctx[:root], ctx[:cwd], ctx[:source] || "declared") |> Record.from_map()
    extra = ctx[:extra_write] |> List.wrap() |> Enum.filter(&is_binary/1)
    %{rec | write: Enum.uniq(rec.write ++ extra), nodelete: rec.nodelete -- extra}
  end

  @doc "Every path the record lets its session write (rw, no-delete data dirs, private tmp)."
  def write_dirs(%Record{} = r), do: Record.writable(r)

  @doc "Does the record allow `op` (:write | :delete | :read) on `path`?"
  def covers?(%Record{} = r, path, op), do: Access.covers?(Record.to_map(r), path, op)

  @doc "What `new` asks beyond `old` (empty = within)."
  def widening(%Record{} = old, %Record{} = new), do: Access.widening(Record.to_map(new), Record.to_map(old))
end
