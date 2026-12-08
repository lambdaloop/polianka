defmodule PoliankaWeb.Actions.RecoveryModelsTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.Actions.Recovery

  test "a done model list is the picker's rows, under result or data" do
    assert {:ok, ["claude-a"]} =
             Recovery.answer_models(%{
               "status" => "applied",
               "result" => %{"accepted" => true, "models" => ["claude-a"]}
             })

    assert {:ok, ["claude-a"]} =
             Recovery.answer_models(%{"status" => "ok", "data" => %{"accepted" => true, "models" => ["claude-a"]}})
  end

  test "a refused model list says why, not an empty picker" do
    refused = %{"accepted" => false, "error" => "jcode lists models but none has a usable login"}

    assert {:error, "jcode lists models but none has a usable login"} =
             Recovery.answer_models(%{"status" => "applied", "result" => refused})
  end

  test "an answer that lists no models, or no list at all, is an error with a reason" do
    assert {:error, "jcode listed no models"} =
             Recovery.answer_models(%{"status" => "applied", "result" => %{"accepted" => true, "models" => []}})

    assert {:error, "jcode's answer had no model list"} =
             Recovery.answer_models(%{"status" => "applied", "result" => %{"accepted" => true, "ev" => "ok"}})
  end

  test "a model list the runtime queued instead of answering says it did not answer in time" do
    queued = %{"accepted" => true, "queued" => true, "detail" => "queued: the runtime is busy"}

    assert {:error, "jcode did not answer the model list in time, try again"} =
             Recovery.answer_models(%{"status" => "applied", "result" => queued})
  end
end
