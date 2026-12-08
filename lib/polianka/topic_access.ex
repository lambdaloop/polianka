defmodule Polianka.TopicAccess do
  @moduledoc """
  Topic-wide access grants: what Lili allowed the whole topic once, through the manager's
  `hub_request_topic_access` card. One grant row per approved card (class `"access"`, scoped to
  the topic, the access it adds under `scope.access`), kept until she revokes it in the Access
  panel (no expiry). Every current and future session of the topic runs inside the union:

    * `Polianka.Access.Bounds.launch_access/6` merges it into a session's launch access
      (writes, commit, network, job hosts);
    * `Polianka.Broker.Glue.cb_grants/2` turns its jobs part into broker `jobs` grants, so a
      `hub_run_approved` job submission it covers runs with no card, at once, with no restart.

  The irreversible broker classes (publish, upload, data_delete) are never part of it: they
  stay one card per action. Reads the edge grant projection (`Polianka.Broker.Grants`).
  """
  alias Polianka.Broker.Grants

  @class "access"

  @doc "The grant class of a topic access grant."
  def class, do: @class

  @doc "Keys a topic grant may carry (the access record's dimensions a manager can ask for)."
  def keys, do: ~w(write data_write commit network jobs job_hosts)

  @doc "The access maps of the topic's open topic-access grants."
  def adds(topic, path \\ Grants.path())

  def adds(topic, path) when is_binary(topic) do
    # read at call time: the grant records when the topic has some, else the projection file (lane C)
    for g <- Grants.applied(topic, path: path),
        to_string(g["class"] || g["cls"]) == @class,
        g["topic"] == topic,
        is_map(a = get_in(g, ["scope", "access"])),
        do: normalize(a)
  end

  def adds(_, _), do: []

  # jobs without named hosts means any host, spelled "*" so a union with a host-limited grant keeps it
  defp normalize(a) do
    if a["jobs"] == true and List.wrap(a["job_hosts"]) == [], do: Map.put(a, "job_hosts", ["*"]), else: a
  end

  @doc "Everything the topic's open access grants add, as one access delta (`%{}` when none)."
  def merged(topic, path \\ Grants.path()) do
    case adds(topic, path) do
      [] -> %{}
      l -> Enum.reduce(l, blank(), &merge(&2, &1))
    end
  rescue
    _ -> %{}
  end

  @doc "A delta with nothing in it."
  def blank,
    do: %{"write" => [], "data_write" => [], "job_hosts" => [], "commit" => false, "jobs" => false, "network" => nil}

  @doc "Union of two deltas: lists joined, flags OR-ed, the wider network."
  def merge(x, y) do
    l = fn k -> Enum.uniq(List.wrap(x[k]) ++ List.wrap(y[k])) end

    %{
      "write" => l.("write"),
      "data_write" => l.("data_write"),
      "job_hosts" => l.("job_hosts"),
      "commit" => x["commit"] == true or y["commit"] == true,
      "jobs" => x["jobs"] == true or y["jobs"] == true,
      "network" => wider(x["network"], y["network"])
    }
  end

  @doc "The wider of two network settings (nil, off, hub-only, on)."
  def wider(a, b), do: Polianka.Access.Policy.wider(a, b)

  @doc """
  The broker `jobs` patterns a delta grants: its job hosts (`Polianka.Access.job_patterns/1`), or
  any host and program (`"*"`) when it grants jobs without naming hosts.
  """
  def job_patterns(delta) do
    hosts = Polianka.Access.job_patterns(%{"job_hosts" => List.wrap(delta["job_hosts"])})
    if hosts == [] and delta["jobs"] == true, do: ["*"], else: hosts
  end

  @doc "The topic's jobs patterns for the broker (`[]` when it has no topic access grant for jobs)."
  def topic_job_patterns(topic, path \\ Grants.path()) do
    # per grant: one grant for any host must not be narrowed by another that names a host
    topic |> adds(path) |> Enum.flat_map(&job_patterns/1) |> Enum.uniq()
  rescue
    _ -> []
  end
end
