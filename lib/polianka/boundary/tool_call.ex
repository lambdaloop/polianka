defmodule Polianka.Boundary.ToolCall do
  @moduledoc """
  Args structs for the hub tools (`hub_send`, `contact_parent`, `hub_status`, `report_update`).
  `parse/2` takes the tool name and the args map (string keys, already through
  `Polianka.Boundary.ToolArgs`). Fields the model sends loosely are kept as sent (the tool
  builders coerce and answer with their own one-line errors, as before); unknown keys stay in
  `extra`. A tool without a struct gives `{:ok, args}`. An args value that is not a map is an error.
  """
  alias Polianka.Boundary.Parse

  defmodule HubSend do
    @moduledoc "`hub_send` args."
    @enforce_keys [:extra]
    defstruct [:to, :text, :as, :lili_asked, :model, :thinking, extra: %{}]
    @type t :: %__MODULE__{}
  end

  defmodule ContactParent do
    @moduledoc "`contact_parent` args."
    @enforce_keys [:extra]
    defstruct [:text, :message, :reason, :next, :turn_kind, extra: %{}]
    @type t :: %__MODULE__{}
  end

  defmodule HubStatus do
    @moduledoc "`hub_status` args."
    @enforce_keys [:extra]
    defstruct [:status_detail, :next_step, :done, :surprise, :quiet, waiting_on: :unset, extra: %{}]
    @type t :: %__MODULE__{}
  end

  defmodule ReportUpdate do
    @moduledoc "`report_update` args."
    @enforce_keys [:extra]
    defstruct title: :unset,
              subtitle: :unset,
              result: :unset,
              body: :unset,
              next: :unset,
              ops: :unset,
              pin: :unset,
              answer: :unset,
              commit: :unset,
              note: :unset,
              extra: %{}

    @doc "The args the report code reads: the keys the model sent (a sent null stays), as a string-keyed map."
    @spec args(t()) :: map()
    def args(%__MODULE__{extra: extra} = s) do
      s
      |> Map.from_struct()
      |> Map.delete(:extra)
      |> Enum.reject(fn {_, v} -> v == :unset end)
      |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
      |> Map.merge(extra)
    end

    @type t :: %__MODULE__{}
  end

  @tools %{
    "hub_send" => {HubSend, ~w(to text as lili_asked model thinking)},
    "contact_parent" => {ContactParent, ~w(text message reason next turn_kind)},
    "hub_status" => {HubStatus, ~w(status_detail next_step done surprise quiet waiting_on)},
    "report_update" => {ReportUpdate, ~w(title subtitle result body next ops pin answer commit note)}
  }

  @spec parse(term(), term()) :: {:ok, struct() | map()} | {:error, term()}
  def parse(tool, args) do
    Parse.check(:tool_call, args, fn
      %{} = a when not is_struct(a) ->
        a = Parse.stringify(a)

        case @tools do
          %{^tool => {mod, keys}} ->
            {fields, extra} = Parse.split(mod, a, keys)
            # a key the model did not send stays :unset (a sent null is different: the report code tells them apart)
            fields =
              if mod == HubStatus and not Map.has_key?(a, "waiting_on"),
                do: %{fields | waiting_on: :unset},
                else: fields

            fields = if mod == ReportUpdate, do: unset(fields, a), else: fields
            {:ok, struct!(mod, Map.put(fields, :extra, extra))}

          _ ->
            {:ok, a}
        end

      _ ->
        {:error, :not_a_map}
    end)
  end

  defp unset(fields, a),
    do: Map.new(fields, fn {k, v} -> {k, if(Map.has_key?(a, Atom.to_string(k)), do: v, else: :unset)} end)

  @doc "The args as the string-keyed map the builders read."
  @spec to_map(struct() | map()) :: map()
  def to_map(%{extra: extra} = s) do
    s
    |> Map.from_struct()
    |> Map.delete(:extra)
    |> Enum.reject(fn {_, v} -> is_nil(v) or v == :unset end)
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
    |> Map.merge(extra)
  end

  def to_map(%{} = m), do: m
end
