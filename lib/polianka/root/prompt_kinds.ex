defmodule Polianka.Root.PromptError do
  @moduledoc "A prompt composition error with a stable `code` (unknown_mode, unknown_role, role_not_allowed, no_prompt_for, missing_var, unknown_var, bad_front_matter)."
  defexception [:code, :message]

  def new(code, message), do: %__MODULE__{code: code, message: message}
end

defmodule Polianka.Root.PromptKinds do
  @moduledoc """
  Families, roles and formats (port of ext/src/prompts/kinds.ts). Pure.

  A *family* (`research`, `ops`, `build`, `studio`) is the internal grouping that `Polianka.Settings.family/1`
  derives from a session's Access / Pace / Plan settings. It only picks the role text files
  (`priv/prompts/<family>/<role>.md`), the default and allowed child roles and the access template. It is
  never a stored choice or a UI label; the old `mode` field of a session row is a legacy value read through
  `Polianka.Settings.of_row/1`. (The functions keep their `mode` names for the family argument.)
  """
  alias Polianka.Root.PromptError

  @modes [
    %{
      mode: "research",
      format: "async",
      default_child_role: "thread",
      meaning: "read only: questions, experiments, diagnosis, audits; never edits tracked code"
    },
    %{
      mode: "ops",
      format: "async",
      default_child_role: "operator",
      meaning:
        "a conversation around (long-running) jobs: training, moving/converting data, pipelines; confirmed data roots"
    },
    %{
      mode: "build",
      format: "gated",
      default_child_role: "builder",
      meaning: "code access: a small fix (diagnosis + diff) or, with plan first, a full spec behind a gate"
    },
    %{
      mode: "studio",
      format: "live",
      default_child_role: "studio",
      meaning: "Pace together: live work with Lili: figures, viewers, curation, design, Q&A, writing"
    }
  ]
  @mode_names Enum.map(@modes, & &1.mode)
  @roles ~w(manager thread operator builder worker reviewer studio treevee_init)

  def modes, do: @modes
  def roles, do: @roles
  def mode?(m), do: m in @mode_names

  @doc "Validate a mode (case/space-insensitive); raises `unknown_mode`."
  def normalize_mode!(m) do
    v = m |> to_s() |> String.trim() |> String.downcase()

    if mode?(v),
      do: v,
      else:
        raise(PromptError.new("unknown_mode", ~s|unknown mode "#{to_s(m)}" (one of #{Enum.join(@mode_names, ", ")})|))
  end

  def mode_or(m, dflt \\ "research")
  def mode_or(m, dflt) when m in [nil, ""], do: dflt

  def mode_or(m, dflt) do
    normalize_mode!(m)
  rescue
    PromptError -> dflt
  end

  def normalize_role!(r) do
    v = r |> to_s() |> String.trim() |> String.downcase()
    if v in @roles, do: v, else: raise(PromptError.new("unknown_role", ~s|unknown role "#{to_s(r)}"|))
  end

  def mode_info!(m),
    do:
      (
        v = normalize_mode!(m)
        Enum.find(@modes, &(&1.mode == v))
      )

  def default_child_role!(m), do: mode_info!(m).default_child_role

  def allowed_child_roles!(m) do
    case normalize_mode!(m) do
      "research" -> ["thread", "reviewer", "treevee_init"]
      "ops" -> ["operator", "reviewer"]
      "build" -> ["builder", "worker", "reviewer"]
      _ -> ["studio", "reviewer"]
    end
  end

  def role_allowed?(m, role, root?) do
    r = normalize_role!(role)
    if root?, do: r == "manager", else: r in allowed_child_roles!(to_s(m))
  rescue
    PromptError -> false
  end

  def role_after_switch(old_role, to, root?) do
    cond do
      root? -> "manager"
      role_allowed?(to, old_role, false) -> normalize_role!(old_role)
      true -> default_child_role!(to)
    end
  end

  # JS String(x): null -> "null", undefined -> "undefined"; we treat nil as "null"
  defp to_s(nil), do: "null"
  defp to_s(s) when is_binary(s), do: s
  defp to_s(s), do: to_string(s)
end
