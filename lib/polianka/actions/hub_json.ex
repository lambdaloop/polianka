defmodule Polianka.Actions.HubJson do
  @moduledoc """
  D71 (TS actionsrt.ts hubJsonGate/proposeEdit/applyEdit, actions/index.ts): the `actions`
  block of the topic folder's `.pi/hub.json` (commands that run outside the sandbox) changes
  only with Lili's approval. A write/edit that changes the block becomes a diff card; a
  shell/ipython write of the file is refused (it can't be diffed). Pure helpers; the card
  lives in `Polianka.Actions.Server`.
  """
  alias Polianka.Actions.Decl

  @max_edit_bytes 64 * 1024
  def max_edit_bytes, do: @max_edit_bytes

  @edit_options [
    %{
      "id" => "approve",
      "label" => "Apply",
      "consequence" => "the root writes exactly this change to .pi/hub.json"
    },
    %{
      "id" => "reject",
      "label" => "Reject",
      "consequence" => "hub.json stays as it is; the session is told"
    }
  ]
  def edit_options, do: @edit_options

  @shell_reason "[polianka action] Not run: this writes .pi/hub.json, whose `actions` block only Lili changes (it can't be diffed from a shell command). Use the edit tool on .pi/hub.json instead: a change to the block becomes a diff card she approves."
  def shell_reason, do: @shell_reason

  def file(repo), do: Path.join(repo, ".pi/hub.json")

  @doc """
  What a tool call does to the actions block: `nil` (does not touch it), `{:shell}` (a shell
  write of the file), or `{:propose, current, proposed, old_block, new_block}`.
  """
  def classify(repo, tool, input, cwd) do
    f = file(repo)
    input = if is_map(input), do: input, else: %{}

    cond do
      tool in ~w(write edit) ->
        p = input["file_path"] || input["path"]

        if is_binary(p) and same_file?(Path.expand(p, cwd || repo), f),
          do: propose(tool, input, f),
          else: nil

      tool in ~w(bash ipython) ->
        text = to_string(input["command"] || input["code"] || "")

        if String.contains?(text, "hub.json") and
             Regex.match?(~r/>|\btee\b|sed\s+-i|\bmv\b|\bcp\b|\brm\b|write|open\(|dump/, text),
           do: {:shell},
           else: nil

      true ->
        nil
    end
  end

  defp same_file?(a, b) do
    a == b or real(a) == real(b)
  end

  defp real(p) do
    case :file.read_link_all(p) do
      {:ok, t} -> Path.expand(to_string(t), Path.dirname(p))
      _ -> p
    end
  end

  defp propose(tool, input, f) do
    current =
      case File.read(f) do
        {:ok, t} -> t
        _ -> nil
      end

    with proposed when is_binary(proposed) <- proposed_text(tool, input, current),
         {:ok, nb} <- Decl.block_of(proposed) do
      ob = if current, do: Decl.block_of(current), else: {:ok, nil}

      case ob do
        {:ok, o} ->
          if same_block?(o, nb),
            do: nil,
            else: {:propose, current, proposed, Decl.plain(o), Decl.plain(nb)}

        {:error, _} ->
          {:propose, current, proposed, nil, Decl.plain(nb)}
      end
    else
      _ -> nil
    end
  end

  def same_block?(a, b), do: Decl.stable(Decl.plain(a)) == Decl.stable(Decl.plain(b))

  @doc "The text a write/edit would leave in the file, or nil when it can't be told."
  def proposed_text("write", input, _), do: if(is_binary(input["content"]), do: input["content"])
  def proposed_text("edit", _input, nil), do: nil

  def proposed_text("edit", input, current) do
    edits =
      case input["edits"] do
        [_ | _] = es ->
          es

        _ ->
          [
            %{
              "oldText" => input["oldText"] || input["old_string"],
              "newText" => input["newText"] || input["new_string"]
            }
          ]
      end

    Enum.reduce_while(edits, current, fn e, t ->
      o = e["oldText"] || e["old_string"]
      n = e["newText"] || e["new_string"]

      with true <- is_binary(o) and o != "" and is_binary(n),
           [a, b] <- String.split(t, o, parts: 2),
           false <- String.contains?(b, o) do
        {:cont, a <> n <> b}
      else
        _ -> {:halt, nil}
      end
    end)
  end

  def proposed_text(_, _, _), do: nil

  @doc "Human-readable diff of two actions blocks: `{summary, text}`."
  def diff(o, n) do
    om = if is_map(o), do: o, else: %{}
    nm = if is_map(n), do: n, else: %{}

    pretty = fn v, pre ->
      JSON.encode!(v) |> pretty_lines() |> Enum.map_join("\n", &(pre <> &1))
    end

    adds =
      for k <- Enum.sort(Map.keys(nm)),
          not Map.has_key?(om, k),
          do: {"+ #{k}", "+ #{k}\n" <> pretty.(nm[k], "+   ")}

    chg =
      for k <- Enum.sort(Map.keys(nm)),
          Map.has_key?(om, k),
          Decl.stable(om[k]) != Decl.stable(nm[k]),
          do: {"~ #{k}", "~ #{k}\n" <> pretty.(om[k], "-   ") <> "\n" <> pretty.(nm[k], "+   ")}

    dels =
      for k <- Enum.sort(Map.keys(om)),
          not Map.has_key?(nm, k),
          do: {"- #{k}", "- #{k}\n" <> pretty.(om[k], "-   ")}

    bad =
      if n != nil and not is_map(n),
        do: [{"! actions is not an object", "! actions = #{JSON.encode!(n)}"}],
        else: []

    all = adds ++ chg ++ dels ++ bad
    {Enum.map(all, &elem(&1, 0)), Enum.map_join(all, "\n", &elem(&1, 1))}
  end

  defp pretty_lines(json), do: [json]

  def sha16(nil), do: nil
  def sha16(t), do: :crypto.hash(:sha256, t) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  @doc "Write the approved text if the file is unchanged since the card: `:ok | {:error, why}`."
  def apply(repo, req) do
    f = file(repo)

    current =
      case File.read(f) do
        {:ok, t} -> t
        _ -> nil
      end

    cond do
      req["file"] != f ->
        {:error, :other_file}

      sha16(current) != req["current_sha"] ->
        {:error, :changed}

      true ->
        tmp = "#{f}.#{System.unique_integer([:positive])}.tmp"
        File.mkdir_p!(Path.dirname(f))

        with :ok <- File.write(tmp, req["proposed"]),
             _ <-
               (case File.stat(f) do
                  {:ok, %{mode: m}} -> File.chmod(tmp, m)
                  _ -> :ok
                end),
             :ok <- File.rename(tmp, f) do
          :ok
        else
          {:error, e} ->
            File.rm(tmp)
            {:error, {:write, e}}
        end
    end
  end
end
