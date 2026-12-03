defmodule Polianka.Access.Record do
  @moduledoc """
  The effective access of one session as a struct (`polianka.access/1` map, struct view).

  `from_map/1` reads today's `polianka.access/1` maps and `<run>/sandbox.json` (also the older
  maps without `record_v`), so old run dirs keep working. `to_map/1` gives the string-keyed map
  the rest of the code still passes around. Fields follow the sandbox spec: `write` (rw),
  `nodelete`, `tmp`, `ro`, `masked`, `network`, `commit_dirs`, `jobs`, `job_hosts`,
  `credentials`, `egress_hosts`, `source`, `argv_sha`.
  """
  alias Polianka.Access.Policy

  @v 2
  defstruct write: [],
            nodelete: [],
            tmp: nil,
            ro: [],
            masked: [],
            network: "off",
            commit: false,
            commit_dirs: [],
            jobs: false,
            job_hosts: [],
            credentials: [],
            egress_hosts: [],
            data_write: [],
            host: [],
            source: "none",
            argv_sha: nil,
            root: nil,
            cwd: nil,
            session: nil,
            profile: nil,
            landlock: false

  @type t :: %__MODULE__{}

  def version, do: @v

  @doc "A record from a `polianka.access/1` map (string keys); nil for anything else."
  def from_map(%{"access_schema" => "polianka.access/1"} = m) do
    lists = %{
      write: "rw",
      nodelete: "nodelete",
      ro: "ro",
      masked: "masked",
      commit_dirs: "commit_dirs",
      job_hosts: "job_hosts",
      credentials: "credentials",
      egress_hosts: "egress_hosts",
      data_write: "data_write",
      host: "host"
    }

    plain = ~w(tmp argv_sha root cwd session profile)a

    fields =
      Map.new(lists, fn {k, key} -> {k, list(m[key])} end)
      |> Map.merge(Map.new(plain, fn k -> {k, m[to_string(k)]} end))

    struct!(__MODULE__, fields)
    |> Map.merge(%{
      network: if(Policy.level?(m["network"]), do: m["network"], else: "on"),
      commit: m["commit"] == true,
      jobs: m["jobs"] == true,
      landlock: m["landlock"] == true,
      source: m["source"] || "none"
    })
  end

  def from_map(_), do: nil

  @doc "The `polianka.access/1` map of a record (what `Polianka.Access` functions take)."
  def to_map(%__MODULE__{} = r) do
    %{
      "access_schema" => Polianka.Access.schema(),
      "record_v" => @v,
      "source" => r.source,
      "session" => r.session,
      "profile" => r.profile,
      "rw" => r.write,
      "nodelete" => r.nodelete,
      "tmp" => r.tmp,
      "host" => r.host,
      "ro" => r.ro,
      "masked" => r.masked,
      "landlock" => r.landlock,
      "argv_sha" => r.argv_sha,
      "root" => r.root,
      "cwd" => r.cwd,
      "network" => r.network,
      "commit" => r.commit,
      "commit_dirs" => r.commit_dirs,
      "jobs" => r.jobs,
      "job_hosts" => r.job_hosts,
      "credentials" => r.credentials,
      "egress_hosts" => r.egress_hosts,
      "data_write" => r.data_write
    }
  end

  @doc "Paths a session may write (rw plus no-delete data dirs plus its private tmp)."
  def writable(%__MODULE__{} = r), do: Enum.uniq(r.write ++ r.nodelete ++ List.wrap(r.tmp && r.tmp["host"]))

  defp list(v), do: v |> List.wrap() |> Enum.filter(&(&1 != nil))
end
