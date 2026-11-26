defmodule PoliankaWeb.ConfigRows do
  @moduledoc """
  The rows of the configuration sections on /settings and /t/:tid/settings: every schema key with its effective
  value and the layer that decides it (`Polianka.Config.source/2`). Test seams (scope `:test`) are not listed.
  A row is editable when its type is a scalar a form can carry; the others are shown read-only.
  """
  alias Polianka.Config
  alias Polianka.Config.Schema

  @scalar [:ms, :seconds, :int, :bool, :string, :path]

  @doc "Rows for /settings (`topic` nil) or one topic's page (only keys that allow a topic override)."
  def rows(topic \\ nil) do
    scope = if topic, do: [topic: topic], else: :global

    for k <- Schema.keys(), listed?(k, topic) do
      %{
        key: Atom.to_string(k.name),
        group: k.group,
        doc: k.doc,
        type: k.type,
        value: text(Config.get(k.name, scope)),
        source: Config.source(k.name, scope),
        editable: k.type in @scalar
      }
    end
  end

  defp listed?(k, nil), do: Enum.any?([:global, :user], &(&1 in k.scopes))
  defp listed?(k, _topic), do: :topic in k.scopes

  @doc "Rows grouped in the schema's group order: `[{group, [row]}]`."
  def grouped(rows) do
    for g <- Schema.groups(), rs = Enum.filter(rows, &(&1.group == g)), rs != [], do: {g, rs}
  end

  @doc "Parse a form string for a key's type: `{:ok, value}` or `{:error, message}`."
  def parse(key, text) do
    case Schema.get(String.to_existing_atom(key)) do
      %{type: t} when t in [:ms, :seconds, :int] ->
        case Integer.parse(String.trim(text)) do
          {n, ""} -> {:ok, n}
          _ -> {:error, "#{key}: expected a whole number"}
        end

      %{type: :bool} ->
        case String.downcase(String.trim(text)) do
          b when b in ~w(true on yes 1) -> {:ok, true}
          b when b in ~w(false off no 0) -> {:ok, false}
          _ -> {:error, "#{key}: expected true or false"}
        end

      %{type: t} when t in [:string, :path] ->
        {:ok, text}

      _ ->
        {:error, "#{key}: not editable here"}
    end
  rescue
    ArgumentError -> {:error, "#{key}: unknown key"}
  end

  defp text(v) when is_binary(v), do: v
  defp text(nil), do: "(unset)"
  defp text(v), do: inspect(v, limit: 8, printable_limit: 120)
end
