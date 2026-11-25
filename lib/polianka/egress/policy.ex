defmodule Polianka.Egress.Policy do
  @moduledoc "Egress host policy: exact and `*.suffix` host matching, ports 443/80 unless listed."
  @vsn 2

  defstruct mode: :allowlist, entries: [], port: 18_080, allow_private: false, grants: []

  @type t :: %__MODULE__{
          mode: :allowlist | :open | atom(),
          entries: [term()],
          port: :inet.port_number(),
          allow_private: boolean(),
          grants: [term()]
        }

  # Hosts found in jcode crates (provider base URLs and OAuth token endpoints).
  @defaults ~w(
    api.anthropic.com platform.claude.com claude.ai console.anthropic.com
    api.openai.com chatgpt.com auth.openai.com
    generativelanguage.googleapis.com oauth2.googleapis.com
    openrouter.ai api.github.com github.com
  )

  # Read-only package/source hosts allowed without an approval card.
  @read_only ~w(
    pypi.org files.pythonhosted.org registry.npmjs.org
    conda.anaconda.org repo.anaconda.com prefix.dev *.prefix.dev
    crates.io static.crates.io index.crates.io
    hex.pm repo.hex.pm builds.hex.pm
    github.com codeload.github.com objects.githubusercontent.com
    raw.githubusercontent.com release-assets.githubusercontent.com
    gitlab.com huggingface.co *.hf.co cdn-lfs.huggingface.co
  )

  # package registries a build session reaches without asking (fetch only, no upload channel)
  @registries ~w(
    crates.io static.crates.io index.crates.io registry.npmjs.org repo.hex.pm hex.pm builds.hex.pm
    pypi.org files.pythonhosted.org github.com codeload.github.com objects.githubusercontent.com
  )

  def registry_hosts, do: @registries
  def model_hosts, do: @defaults
  def read_only_hosts, do: @read_only
  def default_hosts, do: Enum.uniq(@defaults ++ @read_only)

  def new(%__MODULE__{} = p), do: p

  def new(policy) do
    policy = Map.new(policy)
    mode = Map.get(policy, :mode, :allowlist)
    extra = Map.get(policy, :allow, [])
    hosts = if Map.get(policy, :defaults, true), do: default_hosts() ++ extra, else: extra

    %__MODULE__{
      mode: mode,
      entries: Enum.map(hosts, &parse_entry/1),
      port: Map.get(policy, :port, 18_080),
      allow_private: Map.get(policy, :allow_private, false),
      grants: Map.get(policy, :grants, [])
    }
  end

  @doc "Upgrade a policy struct from an older @vsn (missing fields get defaults)."
  def upgrade(%{} = p), do: struct(__MODULE__, Map.delete(p, :__struct__))

  @doc "True if `host` is an IPv4/IPv6 literal."
  def ip_literal?(host), do: match?({:ok, _}, :inet.parse_address(String.to_charlist(host)))

  @doc "Parse a host entry into `{:exact | :suffix, name, ports}`."
  def parse_entry(e) do
    e = String.downcase(String.trim(e))

    {host, ports} =
      case Regex.run(~r/^(.+):(\d+)$/, e) do
        [_, h, p] -> {h, [String.to_integer(p)]}
        _ -> {e, [443, 80]}
      end

    case host do
      "*." <> suffix -> {:suffix, "." <> suffix, ports}
      h -> {:exact, h, ports}
    end
  end

  @doc "True if an entry explicitly lists host:port."
  def listed?(%__MODULE__{entries: es}, host, port) do
    host = String.downcase(host)
    Enum.any?(es, &entry_match?(&1, host, port))
  end

  def entry_match?({:exact, h, ps}, host, port), do: h == host and port in ps
  def entry_match?({:suffix, s, ps}, host, port), do: String.ends_with?(host, s) and port in ps

  @doc """
  `:allow`, `{:allow_checked, :public_only}` (allow_all: caller must reject private IPs) or `:deny`.
  Ports in `Polianka.Sandbox.Blocklist.ports/0` (none by default) are denied even when listed.
  """
  def decide(%__MODULE__{} = p, host, port) do
    cond do
      port in Polianka.Sandbox.Blocklist.ports() -> :deny
      listed?(p, host, port) -> :allow
      p.mode == :allow_all and port in [443, 80] -> :public_only
      true -> :deny
    end
  end

  @doc "Loopback, private, link-local, CGNAT or unspecified address."
  def private_ip?({127, _, _, _}), do: true
  def private_ip?({10, _, _, _}), do: true
  def private_ip?({172, b, _, _}) when b in 16..31, do: true
  def private_ip?({192, 168, _, _}), do: true
  def private_ip?({169, 254, _, _}), do: true
  def private_ip?({100, b, _, _}) when b in 64..127, do: true
  def private_ip?({0, _, _, _}), do: true
  def private_ip?({0, 0, 0, 0, 0, 0, 0, _}), do: true
  def private_ip?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF or a in 0xFE80..0xFEBF, do: true
  def private_ip?({0, 0, 0, 0, 0, 0xFFFF, a, b}), do: private_ip?({div(a, 256), rem(a, 256), div(b, 256), rem(b, 256)})
  def private_ip?(_), do: false
end
