defmodule JcodeProtocol.Frame do
  @moduledoc """
  One protocol frame: a JSON object on one line.

  - `req`: `id`, `type`, `body`.
  - `res`: `id`, `ok`, then `body` when `ok` is true or `error` (`%{"code" => _, "message" => _}`) when false.
  - `ev`: `type`, `body`.

  Unknown top-level fields are kept in `extra` so a frame round-trips unchanged. Bodies stay string-keyed maps.
  `decode/1` checks only the envelope; `JcodeProtocol.Schema` checks bodies.
  """

  @enforce_keys [:kind]
  defstruct v: 1, kind: nil, id: nil, type: nil, ok: nil, body: nil, error: nil, extra: %{}

  @type kind :: :req | :res | :ev
  @type t :: %__MODULE__{
          v: 1,
          kind: kind(),
          id: String.t() | nil,
          type: String.t() | nil,
          ok: boolean() | nil,
          body: map() | nil,
          error: %{required(String.t()) => String.t()} | nil,
          extra: map()
        }

  @known ~w(v kind id type ok body error)
  @kinds %{"req" => :req, "res" => :res, "ev" => :ev}

  @doc "A request frame."
  def req(id, type, body \\ %{}), do: %__MODULE__{kind: :req, id: id, type: type, body: body}

  @doc "A successful response frame."
  def ok(id, body \\ %{}), do: %__MODULE__{kind: :res, id: id, ok: true, body: body}

  @doc "An error response frame."
  def error(id, code, message) when is_binary(message) do
    %__MODULE__{kind: :res, id: id, ok: false, error: %{"code" => to_string(code), "message" => message}}
  end

  @doc "An event frame."
  def ev(type, body \\ %{}), do: %__MODULE__{kind: :ev, type: type, body: body}

  @doc """
  Decodes one line (a trailing `\\n` or `\\r\\n` is allowed) into a frame.
  Errors: `{:error, :frame_too_large}`, `{:error, {:invalid_json, term}}`, `{:error, {:bad_frame, reason}}`.
  """
  @spec decode(binary()) :: {:ok, t()} | {:error, term()}
  def decode(line) when is_binary(line) do
    line = line |> String.trim_trailing("\n") |> String.trim_trailing("\r")

    if byte_size(line) > JcodeProtocol.max_frame_bytes() do
      {:error, :frame_too_large}
    else
      with {:ok, map} <- json_decode(line), do: from_map(map)
    end
  end

  @doc "Builds a frame from a decoded JSON map, checking the envelope."
  @spec from_map(term()) :: {:ok, t()} | {:error, term()}
  def from_map(%{} = map) do
    with :ok <- check_v(map),
         {:ok, kind} <- check_kind(map),
         frame = %__MODULE__{
           kind: kind,
           id: map["id"],
           type: map["type"],
           ok: map["ok"],
           body: map["body"],
           error: map["error"],
           extra: Map.drop(map, @known)
         },
         :ok <- check_shape(frame, map) do
      {:ok, frame}
    end
  end

  def from_map(_), do: {:error, {:bad_frame, :not_an_object}}

  @doc "The frame as a JSON-ready map (only the fields its kind carries, plus `extra`)."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = f) do
    base =
      case f.kind do
        :req -> %{"id" => f.id, "type" => f.type, "body" => f.body}
        :ev -> %{"type" => f.type, "body" => f.body}
        :res when f.ok == true -> %{"id" => f.id, "ok" => true, "body" => f.body}
        :res -> %{"id" => f.id, "ok" => false, "error" => f.error}
      end

    f.extra |> Map.merge(base) |> Map.merge(%{"v" => f.v, "kind" => Atom.to_string(f.kind)})
  end

  @doc "Encodes a frame as one line ending in `\\n`, after the same envelope check as `decode/1`."
  @spec encode(t()) :: {:ok, binary()} | {:error, term()}
  def encode(%__MODULE__{} = frame) do
    map = to_map(frame)

    with {:ok, _} <- from_map(map) do
      json = JSON.encode!(map)

      if byte_size(json) > JcodeProtocol.max_frame_bytes(),
        do: {:error, :frame_too_large},
        else: {:ok, json <> "\n"}
    end
  end

  @doc "Like `encode/1` but raises."
  @spec encode!(t()) :: binary()
  def encode!(frame) do
    case encode(frame) do
      {:ok, line} -> line
      {:error, reason} -> raise ArgumentError, "cannot encode frame: #{inspect(reason)}"
    end
  end

  defp json_decode(line) do
    case JSON.decode(line) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, {:invalid_json, reason}}
    end
  end

  defp check_v(%{"v" => 1}), do: :ok
  defp check_v(%{"v" => v}), do: {:error, {:bad_frame, {:unsupported_version, v}}}
  defp check_v(_), do: {:error, {:bad_frame, {:missing, "v"}}}

  defp check_kind(%{"kind" => kind}) do
    case Map.fetch(@kinds, kind) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, {:bad_frame, {:bad_kind, kind}}}
    end
  end

  defp check_kind(_), do: {:error, {:bad_frame, {:missing, "kind"}}}

  defp check_shape(%{kind: :req}, map) do
    with :ok <- need(map, "id", &is_binary/1), :ok <- need(map, "type", &is_binary/1) do
      need(map, "body", &is_map/1)
    end
  end

  defp check_shape(%{kind: :ev}, map) do
    with :ok <- need(map, "type", &is_binary/1), do: need(map, "body", &is_map/1)
  end

  defp check_shape(%{kind: :res} = f, map) do
    with :ok <- need(map, "id", &is_binary/1),
         :ok <- need(map, "ok", &is_boolean/1) do
      if f.ok, do: need(map, "body", &is_map/1), else: need(map, "error", &error?/1)
    end
  end

  defp need(map, key, ok?) do
    case Map.fetch(map, key) do
      {:ok, value} -> if ok?.(value), do: :ok, else: {:error, {:bad_frame, {:bad_field, key}}}
      :error -> {:error, {:bad_frame, {:missing, key}}}
    end
  end

  defp error?(%{"code" => code, "message" => message}), do: is_binary(code) and is_binary(message)
  defp error?(_), do: false
end
