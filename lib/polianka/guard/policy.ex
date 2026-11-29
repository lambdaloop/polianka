defmodule Polianka.Guard.Policy do
  @moduledoc """
  A session's guard policy, built from its topic access spec (D51) plus the
  machine layout. Pure data: the guard never reads topic state itself.

    * `write`       repo-relative globs the session may write (`"**"` = whole checkout)
    * `data_write`  absolute globs outside the repo (data dirs)
    * `commit`, `network` ("on" | "hub-only" | "off"), `jobs`
    * `root?`       the manager session: not access-checked (manager guard)
    * layout: `repo`, `home`, `tmp`, `mounts`, `scratch` and `protect` globs
  """
  alias Polianka.Access.Policy, as: AccessPolicy
  alias Polianka.Sandbox.Session, as: SandboxSession

  defstruct write: [],
            data_write: [],
            commit: false,
            network: "on",
            jobs: false,
            root?: false,
            enabled: nil,
            repo: "/",
            home: nil,
            tmp: "/tmp",
            mounts: [],
            scratch: [],
            protect: []

  @type t :: %__MODULE__{}

  @doc """
  `access`: the topic access map (string or atom keys: write, data_write,
  commit, network, jobs). `layout`: repo, home, tmp, mounts,
  scratch, protect, root.
  """
  def from_access(access, layout \\ %{}) do
    a = Map.new(access || %{}, fn {k, v} -> {to_string(k), v} end)
    l = Map.new(layout || %{}, fn {k, v} -> {to_string(k), v} end)

    %__MODULE__{
      write: List.wrap(a["write"]),
      data_write: Enum.map(List.wrap(a["data_write"]), &norm_glob/1),
      commit: a["commit"] == true,
      network: a["network"] || "on",
      jobs: a["jobs"] == true
    }
    |> Map.merge(layout_fields(l))
  end

  @doc """
  The policy of an access record (`Polianka.Access` map): its write list is the sandbox's full list
  (`rw` plus no-delete data dirs), so the tool gate and the sandbox agree on what is writable.
  """
  def from_record(rec, layout \\ %{}) when is_map(rec) do
    l = Map.new(layout || %{}, fn {k, v} -> {to_string(k), v} end)

    %__MODULE__{
      write: Polianka.Access.writable(rec),
      data_write: [],
      commit: rec["commit"] == true,
      network: rec["network"] || "on",
      jobs: rec["jobs"] == true
    }
    |> Map.merge(layout_fields(l))
  end

  @doc """
  The tool gate's write roots at launch: the effective access record's full write list, the same
  record the sandbox binds (`Polianka.Sandbox.Session.record/1`). `sandbox_opts` are the sandbox input
  options of the launch (own folders and worktree dirs included); without them the record is the
  session's declared access resolved against `cwd`. A session without a declared access map writes its
  `cwd` (managers and roots: nothing).
  """
  def launch_writes(s, cwd, sandbox_opts \\ nil)

  def launch_writes(_s, _cwd, opts) when is_list(opts) or is_map(opts) do
    opts |> SandboxSession.record() |> AccessPolicy.write_dirs()
  end

  def launch_writes(s, cwd, nil) do
    acc = s["access"]
    ctx = %{root: cwd, cwd: cwd, role: if(is_map(acc), do: nil, else: s["role"])}
    AccessPolicy.effective(acc || %{}, ctx) |> AccessPolicy.write_dirs()
  end

  defp layout_fields(l) do
    %{
      root?: l["root"] == true,
      repo: Path.expand(l["repo"] || "/"),
      home: l["home"] && Path.expand(l["home"]),
      tmp: Path.expand(l["tmp"] || "/tmp"),
      mounts: Enum.map(List.wrap(l["mounts"]), &Path.expand/1),
      scratch: List.wrap(l["scratch"]),
      protect: List.wrap(l["protect"])
    }
  end

  @doc "Accept a Policy, an old-style map (`:writes` roots), or nil."
  def coerce(%__MODULE__{} = p), do: p
  def coerce(nil), do: %__MODULE__{root?: true}

  def coerce(m) when is_map(m) do
    cond do
      Map.has_key?(m, :access) or Map.has_key?(m, "access") ->
        from_access(m[:access] || m["access"], m[:layout] || m["layout"] || %{})

      Map.has_key?(m, :writes) ->
        from_writes(m)

      true ->
        %__MODULE__{root?: true, enabled: m[:enabled]}
    end
  end

  # Absolute write roots. With a `:repo` (the session's checkout) the roots inside it become repo-relative `write`
  # globs, so the protected-path and tracked-file checks apply to them; the roots outside it are data dirs. Without a
  # repo every root is a data dir (the first shape of this map: nothing relative to a checkout is known).
  defp from_writes(%{writes: writes} = m) do
    repo = if is_binary(m[:repo]), do: Path.expand(m.repo)
    {inside, outside} = if repo, do: Enum.split_with(writes, &inside_repo?(&1, repo)), else: {[], writes}

    %__MODULE__{
      write: Enum.map(inside, &rel_root(&1, repo)),
      data_write: Enum.map(outside, &(String.trim_trailing(&1, "/") <> "/**")),
      enabled: m[:enabled]
    }
    |> then(fn p ->
      if repo,
        do: %{p | repo: repo, home: m[:home] && Path.expand(m.home), tmp: Path.expand(m[:tmp] || "/tmp")},
        else: p
    end)
  end

  defp inside_repo?(w, repo), do: Polianka.Guard.Paths.inside?(Path.expand(String.trim_trailing(w, "/")), repo)

  defp rel_root(w, repo) do
    case Path.relative_to(Path.expand(String.trim_trailing(w, "/")), repo) do
      "." -> "**"
      rel -> rel
    end
  end

  # "/data" means the directory and everything under it
  defp norm_glob(g) do
    if String.contains?(g, "*"), do: g, else: String.trim_trailing(g, "/") <> "/**"
  end

  @doc "Glob match: `**` any depth (also zero dirs), `*` within one segment."
  def glob_match?(glob, path) do
    re =
      glob
      |> Regex.escape()
      |> String.replace("/\\*\\*/", "/(?:.*/)?")
      |> String.replace("/\\*\\*", "(?:/.*)?")
      |> String.replace("\\*\\*", ".*")
      |> String.replace("\\*", "[^/]*")

    Regex.match?(~r/\A#{re}\z/, path)
  end

  def describe(%__MODULE__{} = p) do
    w = if p.write == [], do: "read-only", else: "write: #{Enum.join(p.write, ", ")}"
    "#{w} · network: #{p.network} · jobs: #{if p.jobs, do: "on", else: "off"}"
  end
end
