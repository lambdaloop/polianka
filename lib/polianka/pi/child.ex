defmodule Polianka.Pi.Child do
  @moduledoc """
  A pi child of a topic moving to Elixir becomes a jcode child for good (TS `children.ts` `convertToJcode`):
  its pi session file seeds a jcode session in a private home (the layout `Polianka.Edge.Runtime.child_home/2`
  uses under the manager's home: `<root home>/sessions/polianka/<id>/jcode/home`), the cost so far goes to that
  home's `polianka-cost.json`, model and thinking stay as registered. A missing or unreadable pi file never blocks
  the child: it starts with an empty jcode session.

  `convert/2` returns the registry patch (`harness` jcode, the new `session_file`, `cost_base_usd` 0).
  No turn is started: the child is adopted paused/idle and resumes on the next message.
  """
  require Logger
  alias Polianka.Pi.Import

  def home(root_home, id), do: Path.join([root_home, "sessions", "polianka", id, "jcode", "home"])

  def convert(root_home, %{id: id} = s) do
    home = home(root_home, id)
    sid = Import.new_session_id()
    file = s[:session_file]
    name = s[:name] || id

    n =
      try do
        if is_binary(file) and String.ends_with?(file, ".jsonl") and File.exists?(file),
          do: Import.seed_session(home, sid, %{file: file}, s[:cwd], name),
          else: empty(home, sid, s[:cwd], name)
      rescue
        e ->
          Logger.warning("pi→jcode: #{id} conversation not carried over (#{Exception.message(e)}); starting its jcode session empty")
          empty(home, sid, s[:cwd], name)
      end

    cost = s[:cost] || 0
    if is_number(cost) and cost > 0,
      do: Import.write_atomic(Path.join(home, "polianka-cost.json"), JSON.encode!(%{"total" => cost, "byModel" => %{"pi/earlier" => cost}, "unpriced" => %{}}))

    Logger.info("pi→jcode: #{id} (#{name}) now runs on jcode: #{n} messages carried over, cost #{cost}")
    %{"harness" => "jcode", "session_file" => Path.join([home, "sessions", "#{sid}.json"]), "cost_base_usd" => 0,
      "pi_session_file" => file}
  end

  defp empty(home, sid, cwd, name) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    Import.write_atomic(Path.join([home, "sessions", "#{sid}.json"]), JSON.encode!(%{
      "id" => sid, "parent_id" => nil, "title" => name, "custom_title" => name, "created_at" => now, "updated_at" => now,
      "messages" => [], "working_dir" => cwd, "saved" => true, "save_label" => name, "status" => "Active"}))
    0
  end
end
