defmodule Polianka.HarnessParityTest do
  @moduledoc """
  Wire parity with jcode-harness-api: every request Polianka sends is an
  `ApiRequest` variant (tag "req", snake_case) carrying only known fields,
  and every event Polianka matches on is an `ApiEvent` variant (tag "ev")
  with the fields we read. Sources are read from the jcode checkout
  (`PE_JCODE_SRC`, default ../jcode); skipped when it is absent.
  """
  use ExUnit.Case, async: true

  @src System.get_env("PE_JCODE_SRC") ||
         Path.expand("../jcode", File.cwd!())
  @api Path.join(@src, "crates/jcode-harness-api/src")

  # Frames Polianka sends (lib/polianka/jcode/conn.ex, lib/polianka/session/server.ex).
  @requests %{
    "hello" => ~w(min_version max_version client continue_on_disconnect),
    "create_session" => ~w(working_dir system_prompt),
    "attach_session" => ~w(session_id),
    "configure_tools" => ~w(session_id tools),
    "send_message" => ~w(session_id content),
    "tool_result" => ~w(session_id call_id output error),
    "get_history" => ~w(session_id)
  }
  # Events Polianka matches on, with the fields it reads.
  @events %{
    "hello_ok" => ~w(version server capabilities),
    "attached" => ~w(session),
    "text_delta" => ~w(text),
    "text_done" => ~w(message_id),
    "tool_call" => ~w(call_id name input),
    "tool_done" => ~w(call_id),
    "turn_done" => [],
    "message_accepted" => [],
    "wake_requested" => ~w(reason),
    "session_status" => ~w(status),
    "error" => ~w(code message)
  }
  @tool_config ~w(enabled disabled custom system_prompt_append gate owner_token owner_grace_ms)

  @moduletag skip: not File.dir?(@api) && "jcode source not found at #{@api}"

  test "requests are ApiRequest variants with known fields" do
    variants = parse_enum(File.read!(Path.join(@api, "requests.rs")), "ApiRequest")

    for {req, fields} <- @requests do
      assert Map.has_key?(variants, req), "ApiRequest has no #{req}"
      missing = fields -- variants[req]
      assert missing == [], "#{req}: fields #{inspect(missing)} not in #{inspect(variants[req])}"
    end
  end

  test "events we consume are ApiEvent variants with the fields we read" do
    variants = parse_enum(File.read!(Path.join(@api, "events.rs")), "ApiEvent")

    for {ev, fields} <- @events do
      assert Map.has_key?(variants, ev), "ApiEvent has no #{ev}"
      missing = fields -- variants[ev]
      assert missing == [], "#{ev}: fields #{inspect(missing)} not in #{inspect(variants[ev])}"
    end
  end

  test "ToolConfiguration carries the fields Conn sends (owner token included)" do
    src = File.read!(Path.join(@api, "requests.rs")) <> File.read!(Path.join(@api, "events.rs"))
    [body] = Regex.run(~r/pub struct ToolConfiguration\s*\{(.*?)\n\}/s, src, capture: :all_but_first)
    fields = Regex.scan(~r/^\s*pub\s+(\w+)\s*:/m, body, capture: :all_but_first) |> List.flatten()
    assert @tool_config -- fields == []
  end

  test "major version matches Conn" do
    lib = File.read!(Path.join(@api, "lib.rs"))
    [major] = Regex.run(~r/API_VERSION_MAJOR\s*:\s*u32\s*=\s*(\d+)/, lib, capture: :all_but_first)
    assert String.to_integer(major) in Polianka.Jcode.Conn.versions()
  end

  # enum Name { Variant { a: T, #[serde..] b: T }, Unit, ... } -> %{"variant" => ["a", "b"]}
  defp parse_enum(src, name) do
    [body] = Regex.run(~r/pub enum #{name}\s*\{(.*?)\n\}/s, src, capture: :all_but_first)
    body = Regex.replace(~r{//[^\n]*}, body, "")

    Regex.scan(~r/^\s{4}(\w+)\s*(\{(?:[^{}]|\{[^{}]*\})*\})?/m, body)
    |> Map.new(fn
      [_, v] ->
        {snake(v), []}

      [_, v, fields] ->
        fs = Regex.scan(~r/(?:^|[{,\s])(?:pub\s+)?(\w+)\s*:\s*[A-Za-z(<&]/, fields, capture: :all_but_first)
        renamed = Regex.scan(~r/rename\s*=\s*"(\w+)"/, fields, capture: :all_but_first)
        {snake(v), List.flatten(fs ++ renamed)}
    end)
  end

  defp snake(v), do: v |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2") |> String.downcase()
end
