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
    parts = for k <- ~w(hosts remotes paths actions), l = sc[k], l not in [nil, []], do: Enum.map_join(List.wrap(l), ", ", &to_string/1)
    parts = if sc["cmd_regex"] not in [nil, ""], do: parts ++ ["commands like #{sc["cmd_regex"]}"], else: parts
    "#{String.replace(cls || "other", "_", " ")} → #{if parts == [], do: "anything", else: Enum.join(parts, "; ")}"
  end

  @doc "nil when the scope is narrow enough, else the TS message."
  def scope_problem(%{} = scope) do
    cond do
      not Enum.any?(~w(paths hosts remotes cmd_regex actions), &(scope[&1] not in [nil, "", []])) -> @too_broad
      Enum.any?(List.wrap(scope["paths"]), &broad_path?/1) -> @too_broad
      true -> nil
    end
  end

  def scope_problem(_), do: @too_broad

  defp broad_path?(p) do
    pre = p |> to_string() |> String.split(~r/[*?\[{]/, parts: 2) |> hd() |> String.trim_trailing("/")
    pre in ["", "~", "$HOME"] or pre in @broad or length(String.split(pre, "/", trim: true)) < 2
  end

  @doc "A comma / newline separated list (or a list) as trimmed non-empty strings."
  def split(v) when is_list(v), do: v |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == ""))
  def split(v), do: (v || "") |> to_string() |> String.split([",", "\n"]) |> split()
end
