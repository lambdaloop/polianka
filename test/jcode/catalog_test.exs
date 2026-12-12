defmodule Polianka.Jcode.CatalogTest do
  use ExUnit.Case, async: true
  alias Polianka.Jcode.Catalog
  alias Polianka.Tools.Models, as: ToolModels

  test "provider keys and model specs" do
    assert Catalog.provider_key("Claude") == "anthropic"
    assert Catalog.provider_key(" OpenAI ") == "openai"
    assert Catalog.provider_key(nil) == "jcode"
    assert Catalog.model_spec("anthropic", "claude-x") == "claude:claude-x"
    assert Catalog.model_spec("jcode", "gpt-5") == "openai:gpt-5"
    assert Catalog.model_spec(nil, "llama") == "llama"
  end

  test "catalog keeps only providers with a usable login, infers without routes" do
    routes = [
      %{"provider" => "Claude", "model" => "claude-a", "available" => true},
      %{"provider" => "openrouter", "model" => "claude-a", "available" => false},
      %{"provider" => "OpenAI", "model" => "gpt-b", "available" => false}
    ]

    assert Catalog.catalog(["claude-a", "gpt-b", "future-model-9"], routes) == [
             %{"provider" => "anthropic", "id" => "claude-a", "name" => "claude-a", "reasoning" => true},
             %{"provider" => "jcode", "id" => "future-model-9", "name" => "future-model-9", "reasoning" => true}
           ]

    # no list_models answer: the available routes
    assert [%{"id" => "claude-a"}] = Catalog.catalog([], routes)
  end

  test "unavailable and refusal lines" do
    rs = [%{"provider" => "claude", "model" => "m", "available" => false, "detail" => "expired"}]

    assert Catalog.unavailable(rs, "anthropic", "m") ==
             "m is not available on anthropic: expired. Log in with: jcode login --provider claude"

    assert Catalog.unavailable(rs, "openai", "m") == nil

    assert Catalog.refusal("invalid_request: bad model (retried after reloading auth from disk: x)\nmore") ==
             "bad model"
  end

  test "no list and no login is an error that says why, not an empty picker" do
    silent = fn _ -> {:error, :timeout} end
    assert {:error, :timeout} = Catalog.live(silent)

    empty = fn
      %{req: "list_models"} -> {:ok, %{"models" => []}}
      _ -> {:ok, %{}}
    end

    assert {:error, "jcode listed no models"} = Catalog.live(empty)

    no_login = fn
      %{req: "list_models"} ->
        {:ok, %{"models" => ["claude-a"]}}

      %{req: "get_runtime_info"} ->
        {:ok,
         %{"routes" => [%{"provider" => "Claude", "model" => "claude-a", "available" => false, "detail" => "expired"}]}}

      _ ->
        {:ok, %{}}
    end

    assert {:error, "jcode lists models but none has a usable login"} = Catalog.live(no_login)
  end

  test "a failed list falls back to the available routes" do
    fallback = fn
      %{req: "list_models"} ->
        {:error, :timeout}

      %{req: "get_runtime_info"} ->
        {:ok, %{"routes" => [%{"provider" => "Claude", "model" => "claude-a", "available" => true}]}}

      _ ->
        {:ok, %{}}
    end

    assert [%{"id" => "claude-a"}] = Catalog.live(fallback)
  end

  test "refresh waits for a changed list, else answers the old one" do
    {:ok, n} = Agent.start_link(fn -> 0 end)

    req = fn
      %{req: "list_models"} ->
        {:ok, %{"models" => if(Agent.get(n, & &1) >= 2, do: ["a", "new-model"], else: ["a"])}}

      %{req: "runtime_command"} ->
        {:ok, %{}}

      %{req: "get_runtime_info"} ->
        Agent.update(n, &(&1 + 1))
        {:error, :timeout}
    end

    assert [_, %{"id" => "new-model"}] = Catalog.live(req, refresh: true, wait_ms: 1_000, poll_ms: 10)

    same = fn
      %{req: "list_models"} -> {:ok, %{"models" => ["a"]}}
      _ -> {:ok, %{}}
    end

    assert [%{"id" => "a"}] = Catalog.live(same, refresh: true, wait_ms: 50, poll_ms: 10)
  end

  describe "OpenRouter models (as the jcode TUI accepts them)" do
    test "OpenRouter routes form an openrouter group, whatever upstream host they list" do
      routes = [
        %{"provider" => "auto", "api_method" => "openrouter", "model" => "qwen/qwen4-max", "available" => true},
        %{
          "provider" => "Fireworks",
          "api_method" => "openrouter",
          "model" => "moonshotai/kimi-k2",
          "available" => true
        },
        %{"provider" => "Claude", "model" => "claude-a", "available" => true}
      ]

      rows = Catalog.catalog(["qwen/qwen4-max", "moonshotai/kimi-k2", "claude-a"], routes)

      assert %{"provider" => "openrouter", "id" => "qwen/qwen4-max"} in Enum.map(
               rows,
               &Map.take(&1, ["provider", "id"])
             )

      assert %{"provider" => "openrouter", "id" => "moonshotai/kimi-k2"} in Enum.map(
               rows,
               &Map.take(&1, ["provider", "id"])
             )

      refute Enum.any?(rows, &(&1["provider"] in ["auto", "fireworks"]))

      # every listed model is accepted by spawn and switch, and launches as jcode spells it
      for r <- rows do
        assert {:ok, got, _} = ToolModels.resolve_ref("#{r["provider"]}/#{r["id"]}", rows)
        assert got["id"] == r["id"]
        {p, id} = Catalog.split_model("#{got["provider"]}/#{got["id"]}")
        assert {p, id} == {r["provider"], r["id"]}
      end
    end

    test "qwen/qwen4-max resolves with or without the openrouter prefix, even when no OpenRouter row is listed" do
      rows = [%{"provider" => "anthropic", "id" => "claude-opus-5-5", "name" => "claude-opus-5-5"}]

      for m <- ["qwen/qwen4-max", "openrouter/qwen/qwen4-max", "openrouter:qwen/qwen4-max"] do
        assert {:ok, %{"provider" => "openrouter", "id" => "qwen/qwen4-max"}, _} =
                 ToolModels.resolve_ref(m, rows)
      end

      for m <- ["qwen/qwen4-max", "openrouter/qwen/qwen4-max", "openrouter:qwen/qwen4-max", "auto/qwen/qwen4-max"] do
        {p, id} = Catalog.split_model(m)
        assert Catalog.model_spec(p, id) == "openrouter:qwen/qwen4-max"
      end

      assert {:error, _} = ToolModels.resolve_ref("anthropic/claude-opsu-5", rows)
      assert {:error, _} = ToolModels.resolve_ref("claude-opsu-5", rows)
    end
  end
end
