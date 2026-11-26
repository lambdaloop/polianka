defmodule PoliankaWeb.ReportLive.Seen do
  @moduledoc """
  What a viewer has already seen of a session's living report (TS `reports.mark_seen` / `report_seen`):
  the highest report rev and the time of the last visit, per (session, viewer). Stored in the topic
  event store's meta table under `report_seen:<nid>:<by>` as `"<rev>|<iso at>"`. Never moves back.
  The backend is swappable (`config :polianka, :test_report_seen, Mod`) so tests use an in-memory store.
  """

  @callback get(String.t(), String.t()) :: %{rev: integer | nil, at: String.t() | nil}
  @callback put(String.t(), String.t(), integer, String.t()) :: :ok

  def mod, do: Polianka.Config.get(:test_report_seen) || __MODULE__.Meta

  @doc "Seen state for nid/by: `%{rev: nil, at: nil}` when never seen."
  def get(nid, by), do: safe(fn -> mod().get(to_string(nid), to_string(by)) end, %{rev: nil, at: nil})

  @doc "Record that `by` saw rev `rev` of nid now (monotonic in rev)."
  def mark(nid, by, rev, at \\ nil) do
    at = at || DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
    old = get(nid, by)
    rev = max(rev || 0, old.rev || 0)
    safe(fn -> mod().put(to_string(nid), to_string(by), rev, at) end, :ok)
  end

  def key(nid, by), do: "report_seen:#{nid}:#{by}"

  def decode(v) when is_binary(v) do
    case String.split(v, "|", parts: 2) do
      [r, at] ->
        %{
          rev:
            case Integer.parse(r) do
              {i, _} -> i
              _ -> nil
            end,
          at: if(at == "", do: nil, else: at)
        }

      _ ->
        %{rev: nil, at: nil}
    end
  end

  def decode(_), do: %{rev: nil, at: nil}

  defp safe(f, dflt) do
    f.()
  rescue
    _ -> dflt
  catch
    :exit, _ -> dflt
  end

  defmodule Meta do
    @moduledoc false
    @behaviour PoliankaWeb.ReportLive.Seen
    alias PoliankaWeb.ReportLive.Seen

    @impl true
    def get(nid, by) do
      case Polianka.Topic.store().meta_get(Polianka.Topic.store_name(), Seen.key(nid, by)) do
        {:ok, v} -> Seen.decode(v)
        _ -> %{rev: nil, at: nil}
      end
    end

    @impl true
    def put(nid, by, rev, at) do
      Polianka.Topic.store().meta_put(Polianka.Topic.store_name(), Seen.key(nid, by), "#{rev}|#{at}")
      :ok
    end
  end

  defmodule Mem do
    @moduledoc "In-memory backend (tests, dev nodes without a store)."
    @behaviour PoliankaWeb.ReportLive.Seen
    alias PoliankaWeb.ReportLive.Seen

    defp agent do
      case Process.whereis(__MODULE__) do
        nil ->
          case Agent.start(fn -> %{} end, name: __MODULE__) do
            {:ok, p} -> p
            {:error, {:already_started, p}} -> p
          end

        p ->
          p
      end
    end

    def reset, do: Agent.update(agent(), fn _ -> %{} end)

    @impl true
    def get(nid, by), do: Agent.get(agent(), &Map.get(&1, Seen.key(nid, by), %{rev: nil, at: nil}))

    @impl true
    def put(nid, by, rev, at), do: Agent.update(agent(), &Map.put(&1, Seen.key(nid, by), %{rev: rev, at: at}))
  end
end
