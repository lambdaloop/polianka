defmodule JcodeProtocol.Schema do
  @moduledoc """
  `jcode/protocol/supervisor.v1.schema.json`, read at compile time, and a validator for the JSON Schema subset it
  uses: `type`, `properties`, `required`, `enum`, `const`, `items`, `$ref` (into `#/$defs`) and `oneOf`.
  Other keywords (`description`, `x-*`) are annotations. Unknown object fields are allowed.

  Errors are `{pointer, reason}` pairs, the pointer a JSON pointer into the validated value (`""` is the root).
  """

  @path Path.expand("../../../../protocol/supervisor.v1.schema.json", __DIR__)
  @external_resource @path
  @schema @path |> File.read!() |> JSON.decode!()
  @messages Map.fetch!(@schema, "x-messages")
  @kinds ~w(req res ev)

  @type error :: {String.t(), term()}

  @doc "The whole schema as a decoded map."
  def schema, do: @schema

  @doc "Absolute path of the schema file this module was compiled from."
  def path, do: @path

  @doc "The message types in `x-messages`, sorted."
  @spec types() :: [String.t()]
  def types, do: @messages |> Map.keys() |> Enum.sort()

  @doc "The `x-messages` table: type => %{\"req\" => ref, \"res\" => ref, \"ev\" => ref, ...}."
  def messages, do: @messages

  @doc "The kinds a message type has (`[\"req\", \"res\"]` or `[\"ev\"]`)."
  @spec kinds(String.t()) :: [String.t()]
  def kinds(type), do: for(k <- @kinds, Map.has_key?(Map.get(@messages, type, %{}), k), do: k)

  @doc "Body variants of a message type (`hello` has `rust` and `jcode`), `[]` for most."
  @spec variants(String.t()) :: [String.t()]
  def variants(type), do: @messages |> Map.get(type, %{}) |> Map.get("variants", [])

  @doc "Fixture file names beyond one per message body (`x-extra-fixtures`)."
  def extra_fixtures, do: Map.get(@schema, "x-extra-fixtures", [])

  @doc "`x-max-frame-bytes`."
  def max_frame_bytes, do: Map.fetch!(@schema, "x-max-frame-bytes")

  @doc "Validates a frame (a `JcodeProtocol.Frame` or a decoded JSON map) against the envelope (`$defs/Frame`)."
  @spec validate_frame(JcodeProtocol.Frame.t() | map()) :: :ok | {:error, [error()]}
  def validate_frame(%JcodeProtocol.Frame{} = frame), do: frame |> JcodeProtocol.Frame.to_map() |> validate_frame()
  def validate_frame(map), do: validate(%{"$ref" => @schema["$ref"]}, map)

  @doc """
  Validates a body against the definition `x-messages[type][kind]`. `kind` is `:req | :res | :ev` or a string.
  Unknown type: `{:error, [{"", {:unknown_type, type}}]}`; a kind the type lacks: `{:unknown_kind, type, kind}`.
  """
  @spec validate_body(String.t(), atom() | String.t(), term()) :: :ok | {:error, [error()]}
  def validate_body(type, kind, body) do
    kind = to_string(kind)

    case Map.fetch(@messages, type) do
      :error ->
        {:error, [{"", {:unknown_type, type}}]}

      {:ok, msg} when kind in @kinds and is_map_key(msg, kind) ->
        validate(%{"$ref" => Map.fetch!(msg, kind)}, body)

      {:ok, _} ->
        {:error, [{"", {:unknown_kind, type, kind}}]}
    end
  end

  @doc """
  Validates a whole frame: the envelope, then the body of a request or event by its `type`. A response carries no
  type, so pass the request's type as `type` to check its body too (an error response needs none).
  """
  @spec validate_message(JcodeProtocol.Frame.t() | map(), String.t() | nil) :: :ok | {:error, [error()]}
  def validate_message(frame, type \\ nil)

  def validate_message(%JcodeProtocol.Frame{} = frame, type),
    do: frame |> JcodeProtocol.Frame.to_map() |> validate_message(type)

  def validate_message(map, type) do
    with :ok <- validate_frame(map) do
      case map do
        %{"kind" => "res", "ok" => true, "body" => body} when is_binary(type) -> validate_body(type, "res", body)
        %{"kind" => "res"} -> :ok
        %{"kind" => kind, "type" => t, "body" => body} -> prefix(validate_body(t, kind, body), "/body")
      end
    end
  end

  @doc "Validates `value` against a schema node of the subset (resolving `$ref` against this schema)."
  @spec validate(map(), term()) :: :ok | {:error, [error()]}
  def validate(node, value) do
    case check(node, value, []) do
      [] -> :ok
      errors -> {:error, Enum.map(errors, fn {path, reason} -> {pointer(path), reason} end)}
    end
  end

  # --- validator: returns a list of {reversed path, reason} ---

  defp check(node, value, path) do
    Enum.flat_map(node, fn {key, arg} -> keyword(key, arg, node, value, path) end)
  end

  defp keyword("$ref", ref, _node, value, path), do: check(resolve(ref), value, path)

  defp keyword("type", type, _node, value, path) do
    if type?(type, value), do: [], else: [{path, {:type, type}}]
  end

  defp keyword("const", c, _node, value, path), do: if(value == c, do: [], else: [{path, {:const, c}}])

  defp keyword("enum", values, _node, value, path),
    do: if(Enum.any?(values, &(&1 == value)), do: [], else: [{path, {:enum, values}}])

  defp keyword("required", keys, _node, value, path) when is_map(value),
    do: for(k <- keys, not Map.has_key?(value, k), do: {path, {:required, k}})

  defp keyword("properties", props, _node, value, path) when is_map(value) do
    Enum.flat_map(props, fn {k, sub} ->
      case Map.fetch(value, k) do
        {:ok, v} -> check(sub, v, [k | path])
        :error -> []
      end
    end)
  end

  defp keyword("items", sub, _node, value, path) when is_list(value) do
    value |> Enum.with_index() |> Enum.flat_map(fn {v, i} -> check(sub, v, [Integer.to_string(i) | path]) end)
  end

  defp keyword("oneOf", subs, _node, value, path) do
    results = Enum.map(subs, &check(&1, value, path))

    case Enum.count(results, &(&1 == [])) do
      1 -> []
      0 -> [{path, {:one_of, :none_matched, results |> List.flatten() |> Enum.map(&fmt/1)}}]
      n -> [{path, {:one_of, {:matched, n}}}]
    end
  end

  # annotations, and properties/required/items on values of another type (`type` reports those)
  defp keyword(_key, _arg, _node, _value, _path), do: []

  defp type?("object", v), do: is_map(v)
  defp type?("array", v), do: is_list(v)
  defp type?("string", v), do: is_binary(v)
  defp type?("boolean", v), do: is_boolean(v)
  defp type?("null", v), do: is_nil(v)
  defp type?("number", v), do: is_number(v)
  defp type?("integer", v), do: is_integer(v) or (is_float(v) and Float.round(v) == v)
  defp type?(types, v) when is_list(types), do: Enum.any?(types, &type?(&1, v))

  defp resolve("#/$defs/" <> name = ref) do
    case Map.fetch(@schema["$defs"], name) do
      {:ok, node} -> node
      :error -> raise ArgumentError, "unresolved $ref #{ref}"
    end
  end

  defp resolve(ref), do: raise(ArgumentError, "unsupported $ref #{ref}")

  defp fmt({path, reason}), do: {pointer(path), reason}

  defp pointer(path), do: path |> Enum.reverse() |> Enum.map_join(&("/" <> escape(&1)))

  defp escape(seg), do: seg |> String.replace("~", "~0") |> String.replace("/", "~1")

  defp prefix(:ok, _), do: :ok
  defp prefix({:error, errors}, pre), do: {:error, Enum.map(errors, fn {p, r} -> {pre <> p, r} end)}
end
