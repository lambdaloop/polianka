defmodule Polianka.Asks.AnswerCheck do
  @moduledoc """
  Answer validation for an ask card (port of TS asks.ts answer + normalizeAnswers, asks.ts:199-221,
  :426-431). Pure: `check(ask, args)` returns `{:ok, args}` (question-set `answers` normalized) or
  `{:error, reason}` with the TS wording.

  * a question set needs every question answered (unknown question ids and options refused, one
    option unless `multi`, an option when free text is off; a partial set may skip questions
    unless the question says `skip: false`)
  * `answers` on an ask that is not a question set is refused
  * an option must be one of the card's options; without one, text is needed and free text allowed
  * a review card's edit/reject needs a note
  """

  @spec check(map, map) :: {:ok, map} | {:error, String.t()}
  def check(ask, args) when is_map(ask) and is_map(args) do
    qs = ask["questions"] |> decode() |> List.wrap()

    if qs != [] do
      with {:ok, answers} <- normalize_answers(ask, qs, args["answers"]), do: {:ok, Map.put(args, "answers", answers)}
    else
      single(ask, args)
    end
  end

  def check(_ask, args), do: {:ok, args}

  @doc "Option ids of a card or question (maps by id/label, or plain strings)."
  def option_ids(opts),
    do: for(o <- List.wrap(opts), do: if(is_map(o), do: to_string(o["id"] || o["label"]), else: to_string(o)))

  defp single(ask, args) do
    option = blank(args["option"] || args["answer"])
    text = blank(args["text"])
    ids = option_ids(decode(ask["options"]))

    cond do
      args["answers"] != nil ->
        {:error, "answers: this ask is not a question set"}

      option != nil and ids != [] and to_string(option) not in ids ->
        {:error, "option must be one of #{Enum.join(ids, ", ")}"}

      option == nil and not (text != nil and free?(ask["allow_free_text"])) ->
        {:error, "option required (free text not allowed)"}

      ask["kind"] == "review" and to_string(option) in ["edit", "reject"] and text == nil ->
        {:error, "edit/reject need a note"}

      true ->
        {:ok, args}
    end
  end

  defp normalize_answers(ask, qs, raw) when is_map(raw) do
    qids = Enum.map(qs, &to_string(&1["id"]))

    case Enum.find(Map.keys(raw), &(to_string(&1) not in qids)) do
      nil -> Enum.reduce_while(qs, {:ok, %{}}, fn q, {:ok, acc} -> one(ask, q, raw[to_string(q["id"])], acc) end)
      k -> {:error, "answers: unknown question #{k}"}
    end
  end

  defp normalize_answers(_ask, qs, _raw),
    do:
      {:error,
       "answers: {#{qs |> Enum.map(&to_string(&1["id"])) |> Enum.join(", ")}: {option|options|text}} required for a question set"}

  defp one(ask, q, r, acc) do
    qid = to_string(q["id"])
    r = if is_map(r), do: r, else: if(is_binary(r), do: %{"option" => r}, else: nil)
    skipped? = r == nil or r["skipped"] == true or r["skip"] == true

    if ask["allow_partial"] in [true, 1] and skipped? do
      skip_answer(q, qid, acc)
    else
      answered(q, qid, r || %{}, acc)
    end
  end

  defp skip_answer(q, qid, acc) do
    if q["skip"] in [false, 0],
      do: {:halt, {:error, "answers.#{qid}: this question can't be skipped"}},
      else: {:cont, {:ok, Map.put(acc, qid, %{"option" => nil, "text" => nil, "skipped" => true})}}
  end

  defp answered(q, qid, r, acc) do
    text = blank(r["text"])
    text = text && String.trim(text)
    ids = chosen_ids(r)
    qopts = option_ids(q["options"])
    free? = free?(q["allow_free_text"])

    cond do
      Enum.any?(ids, &(&1 not in qopts)) ->
        {:halt, {:error, "answers.#{qid}: option must be one of #{Enum.join(qopts, ", ")}"}}

      length(ids) > 1 and q["multi"] not in [true, 1] ->
        {:halt, {:error, "answers.#{qid}: choose one option"}}

      ids == [] and not (text != nil and free?) ->
        {:halt,
         {:error, "answers.#{qid}: #{if free?, do: "an option or text is required", else: "an option is required"}"}}

      true ->
        a =
          if q["multi"] in [true, 1],
            do: %{"option" => nil, "options" => ids, "text" => text},
            else: %{"option" => List.first(ids), "text" => text}

        {:cont, {:ok, Map.put(acc, qid, a)}}
    end
  end

  defp chosen_ids(r) do
    cond do
      is_list(r["options"]) -> Enum.map(r["options"], &to_string/1)
      blank(r["option"]) != nil -> [to_string(r["option"])]
      true -> []
    end
  end

  defp decode(v) when is_binary(v),
    do:
      (case JSON.decode(v) do
         {:ok, d} -> d
         _ -> nil
       end)

  defp decode(v), do: v

  defp free?(v), do: v not in [false, 0, "false"]

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  # an answer text that is not text (a number, a map) is no text at all
  defp blank(_), do: nil
end
