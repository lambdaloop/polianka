defmodule Polianka.Egress.Policy do
  @moduledoc "Egress host policy: exact and `*.suffix` host matching, ports 443/80 unless listed."
  @vsn 1

  defstruct mode: :allowlist, entries: [], port: 18_080

  # Hosts found in jcode crates (provider base URLs and OAuth token endpoints).
  @defaults ~w(
    api.anthropic.com platform.claude.com claude.ai console.anthropic.com
    api.openai.com chatgpt.com auth.openai.com
    generativelanguage.googleapis.com oauth2.googleapis.com
    openrouter.ai api.github.com github.com
  )

  def default_hosts, do: @defaults

  def new(%__MODULE__{} = p), do: p

  def new(policy) do
    policy = Map.new(policy)
    mode = Map.get(policy, :mode, :allowlist)
    extra = Map.get(policy, :allow, [])
    hosts = if Map.get(policy, :defaults, true), do: @defaults ++ extra, else: extra
    %__MODULE__{mode: mode, entries: Enum.map(hosts, &parse_entry/1), port: Map.get(policy, :port, 18_080)}
  end

  defp parse_entry(e) do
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

    Enum.any?(es, fn
      {:exact, h, ps} -> h == host and port in ps
      {:suffix, s, ps} -> String.ends_with?(host, s) and port in ps
    end)
  end

  @doc "`:allow`, `{:allow_checked, :public_only}` (allow_all: caller must reject private IPs) or `:deny`."
  def decide(%__MODULE__{} = p, host, port) do
    cond do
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
