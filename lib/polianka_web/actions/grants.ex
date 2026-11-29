defmodule PoliankaWeb.Actions.Grants do
  @moduledoc "Grant scope rules of the Python hub (`ledger/__init__.py`: GRANT_CLASSES, NARROW_KEYS, describe_grant, scope_problem)."

  @classes ~w(data_delete publish upload topic_action)
  @narrow ~w(paths hosts remotes actions)
  @broad ["/", "~", "$HOME", "/home", "/groups", "/nrs", "/mnt", "/scratch", "/tmp", "/data", "/Users"]
  @too_broad "A grant needs a narrow scope (paths, hosts, remotes or a command pattern); `/`, home and mount roots are not allowed."

  def classes, do: @classes
  def narrow_keys, do: @narrow

  @doc "`upload → api.figshare.com` (mirrors ext describeGrant)."
  def describe(cls, scope) do
    sc = scope || %{}

    parts =
      for k <- ~w(hosts remotes paths actions),
          l = sc[k],
          l not in [nil, []],
          do: Enum.map_join(List.wrap(l), ", ", &to_string/1)

    parts = if sc["cmd_regex"] not in [nil, ""], do: parts ++ ["commands like #{sc["cmd_regex"]}"], else: parts
    "#{String.replace(cls || "other", "_", " ")} → #{if parts == [], do: "anything", else: Enum.join(parts, "; ")}"
  end

  @doc "nil when the scope is narrow enough, else the TS message."
  def scope_problem(%{} = scope) do
    cond do
      not Enum.any?(~w(paths hosts remotes cmd_regex actions), &(scope[&1] not in [nil, "", []])) -> @too_broad
      scope["any"] not in [nil, false] -> @too_broad
      Enum.any?(List.wrap(scope["paths"]), &broad_path?/1) -> @too_broad
      Enum.any?(List.wrap(scope["hosts"]) ++ List.wrap(scope["remotes"]), &wild_dest?/1) -> @too_broad
      Enum.any?(List.wrap(scope["actions"]), &wild_action?/1) -> @too_broad
      broad_regex?(scope["cmd_regex"]) -> @too_broad
      true -> nil
    end
  end

  def scope_problem(_), do: @too_broad

  # R12: a host/remote must name one destination; `*`, `*.com` and other bare wildcards are refused
  defp wild_dest?(d) do
    d = d |> to_string() |> String.trim() |> String.downcase()
    rest = String.replace_prefix(d, "*.", "")

    d in ["", "*", "any", "all"] or String.contains?(rest, ["*", "?", "["]) or
      (rest != d and length(String.split(rest, ".", trim: true)) < 2)
  end

  # an action pattern made only of wildcards (`*`, `**`, `?`) or "any"/"all" would allow every command
  defp wild_action?(a) do
    a = a |> to_string() |> String.trim() |> String.downcase()
    a in ["", "any", "all"] or Regex.match?(~r/\A[*?\s]+\z/, a)
  end

  defp broad_regex?(nil), do: false
  defp broad_regex?(""), do: false

  defp broad_regex?(r) do
    case Regex.compile(to_string(r)) do
      {:ok, re} -> Regex.match?(re, "") or Regex.match?(re, "x") or Regex.match?(re, "rm -rf /")
      _ -> true
    end
  end

  defp broad_path?(p) do
    p = to_string(p)

    p =
      if String.starts_with?(p, "/"),
        do:
          (case Polianka.PathSafe.normalize(p) do
             {:ok, n} -> n
             :error -> "/"
           end),
        else: p

    pre = p |> to_string() |> String.split(~r/[*?\[{]/, parts: 2) |> hd() |> String.trim_trailing("/")
    segs = String.split(pre, "/", trim: true)
    pre in ["", "~", "$HOME"] or pre in @broad or length(segs) < 2 or home_dir?(segs)
  end

  # `/home/<user>`, `/groups/<lab>`, `~/` and the like: a person's or a lab's whole tree
  defp home_dir?([root, _]), do: root != "tmp" and ("/" <> root) in @broad
  defp home_dir?(_), do: false

  @doc "A comma / newline separated list (or a list) as trimmed non-empty strings."
  def split(v) when is_list(v), do: v |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == ""))
  def split(v), do: (v || "") |> to_string() |> String.split([",", "\n"]) |> split()
end
