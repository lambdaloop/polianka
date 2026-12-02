defmodule Polianka.Tools.Hub.AccessDelta do
  @moduledoc """
  The access arithmetic behind the access request tools: reading the access a call asks for, merging two
  access deltas, rendering what a delta adds to the current access, and naming the keys no sandbox
  dimension expresses.
  """

  alias Polianka.Access.Policy
  import Polianka.Tools.Hub.Common, only: [strs: 1]

  @access_keys ~w(write data_write commit network jobs job_hosts)

  @wrapper_keys ~w(access add why meanwhile repair session node intent reason)

  @doc false
  def access_add(a) do
    src = Enum.reduce(["access", "add"], a, fn k, acc -> if is_map(a[k]), do: Map.merge(acc, a[k]), else: acc end)

    net =
      case src["network"] do
        n when is_binary(n) -> n
        %{} -> "on"
        _ -> nil
      end

    %{
      "write" => strs(src["write"]),
      "data_write" => strs(src["data_write"]),
      "job_hosts" => strs(src["job_hosts"]),
      "commit" => src["commit"] == true,
      "jobs" => src["jobs"] == true,
      "network" => if(Policy.level?(net), do: net)
    }
  end

  # keys a request names that no sandbox dimension expresses (delete, ssh, a path to unmask...):
  # silently dropping them made the request look covered ("Already allowed", access-v2-fix shape 6)
  @doc false
  def unknown_access_keys(a) do
    flat = for {k, _} <- a, k not in @wrapper_keys, do: k
    nested = for k <- ["access", "add"], is_map(a[k]), {kk, _} <- a[k], do: kk
    Enum.uniq(flat ++ nested) -- @access_keys
  end

  @doc false
  def unknown_routes(keys) do
    hints = [
      {~w(delete rm data_delete), "Deleting files: hub_run_approved with class data_delete."},
      {~w(ssh bjobs bsub cluster lsf),
       "Cluster jobs and ssh: hub_run_approved with class jobs (the allowlisted jobs route); ~/.ssh stays masked in the sandbox."},
      {~w(upload publish push), "Push/upload: hub_run_approved with class publish or upload."}
    ]

    t =
      for {ks, h} <- hints, Enum.any?(keys, fn k -> Enum.any?(ks, &String.contains?(String.downcase(k), &1)) end), do: h

    Enum.join(if(t == [], do: ["Ask Lili in a hub_ask if you need it."], else: t), " ")
  end

  @doc false
  def merge_add(x, y) do
    %{
      "write" => Enum.uniq((x["write"] || []) ++ (y["write"] || [])),
      "data_write" => Enum.uniq((x["data_write"] || []) ++ (y["data_write"] || [])),
      "job_hosts" => Enum.uniq((x["job_hosts"] || []) ++ (y["job_hosts"] || [])),
      "commit" => x["commit"] == true or y["commit"] == true,
      "jobs" => x["jobs"] == true or y["jobs"] == true,
      "network" => wider(x["network"], y["network"])
    }
  end

  @doc false
  def wider(a, b), do: Policy.wider(a, b)

  @doc "The access after adding `add` to `cur` (lists union, flags OR, the wider network)."
  def merge_access(cur, add) do
    cur
    |> Map.put("write", Enum.uniq((cur["write"] || []) ++ (add["write"] || [])))
    |> Map.put("data_write", Enum.uniq((cur["data_write"] || []) ++ (add["data_write"] || [])))
    |> Map.put("job_hosts", Enum.uniq((cur["job_hosts"] || []) ++ (add["job_hosts"] || [])))
    |> Map.put("commit", cur["commit"] == true or add["commit"] == true)
    |> Map.put("jobs", cur["jobs"] == true or add["jobs"] == true or (add["job_hosts"] || []) != [])
    |> Map.put("network", wider(cur["network"], add["network"]))
  end

  @doc false
  def add_lines(cur, add) do
    Enum.map((add["write"] || []) -- (cur["write"] || []), &"+ writes #{&1}") ++
      Enum.map((add["data_write"] || []) -- (cur["data_write"] || []), &"+ data #{&1}") ++
      if(add["commit"] == true and cur["commit"] != true, do: ["+ commits"], else: []) ++
      if(add["network"] && wider(cur["network"], add["network"]) != cur["network"],
        do: ["+ network: #{add["network"]}"],
        else: []
      ) ++
      if(add["jobs"] == true and cur["jobs"] != true, do: ["+ jobs"], else: []) ++
      Enum.map((add["job_hosts"] || []) -- (cur["job_hosts"] || []), &"+ job host #{&1}")
  end

  # "/", "/**", "~", "*" and the like: never granted to a session through the manager
  @doc false
  def broad_write?(add), do: Enum.any?(List.wrap(add["write"]) ++ List.wrap(add["data_write"]), &broad_path?/1)

  @doc false
  def broad_path?(p), do: String.trim_trailing(to_string(p), "/") in ["", "*", "**", "/*", "/**", "~", "~/*", "~/**"]

  @doc false
  def topic_access_titles(p) do
    Enum.map(p["write"] || [], &("write " <> Path.basename(String.trim_trailing(&1, "/**")))) ++
      Enum.map(p["data_write"] || [], &("data " <> Path.basename(String.trim_trailing(&1, "/**")))) ++
      if(p["commit"] == true, do: ["commit"], else: []) ++
      if(p["network"], do: ["network #{p["network"]}"], else: []) ++
      if(p["jobs"] == true or (p["job_hosts"] || []) != [], do: ["jobs"], else: [])
  end
end
