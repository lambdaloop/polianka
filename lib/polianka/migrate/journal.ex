defmodule Polianka.Migrate.Journal do
  @moduledoc """
  The window's journal: one JSON line per event in `<data dir>/migration/<epoch>.log` (mode 0600), flushed at
  phase edges. The catalog window row is the truth, the journal is what a person reads afterwards. A line is
  `{"ts", "epoch", "phase", "topic", "msg", ...}`; every line is also echoed to the operator's terminal.
  """
  alias Polianka.EventStore.Fsync
  alias Polianka.Persist.Raw

  defstruct [:path, :epoch, :echo]

  @doc "Open (or reopen) the journal of `epoch`. Options: `dir:` (default `<data dir>/migration`), `echo:` (fn/1, default prints)."
  def open(epoch, opts \\ []) do
    dir = opts[:dir] || default_dir()
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{epoch}.log")
    unless File.exists?(path), do: Raw.write!(:log, path, "")
    File.chmod!(path, 0o600)
    %__MODULE__{path: path, epoch: epoch, echo: Keyword.get(opts, :echo, &IO.puts/1)}
  end

  @doc "Append one event; `kv` adds fields to the line."
  def event(%__MODULE__{} = j, phase, topic, msg, kv \\ %{}) do
    line =
      kv
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.merge(%{
        "ts" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "epoch" => j.epoch,
        "phase" => to_string(phase),
        "topic" => topic,
        "msg" => msg
      })

    Raw.append!(:log, j.path, JSON.encode!(line) <> "\n")
    if is_function(j.echo, 1), do: j.echo.(render(line))
    :ok
  end

  @doc "Flush the journal to disk (called at phase edges)."
  def sync(%__MODULE__{path: path}) do
    Fsync.sync_file(path)
    :ok
  end

  @doc "The decoded lines of an epoch's journal, oldest first."
  def read(epoch, opts \\ []) do
    path = Path.join(opts[:dir] || default_dir(), "#{epoch}.log")

    case File.read(path) do
      {:ok, text} ->
        for l <- String.split(text, "\n", trim: true), {:ok, m} <- [JSON.decode(l)], do: m

      _ ->
        []
    end
  end

  @doc "The last `n` lines of an epoch's journal."
  def tail(epoch, n, opts \\ []), do: epoch |> read(opts) |> Enum.take(-n)

  @doc "One readable line for the terminal."
  def render(line) do
    who = if line["topic"], do: " [#{line["topic"]}]", else: ""
    "#{String.slice(line["ts"] || "", 11, 8)} #{line["phase"]}#{who} #{line["msg"]}"
  end

  defp default_dir, do: Path.join(Polianka.Config.get(:data_dir), "migration")
end
