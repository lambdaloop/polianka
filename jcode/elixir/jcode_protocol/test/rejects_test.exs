defmodule JcodeProtocol.RejectsTest do
  use ExUnit.Case, async: true

  alias JcodeProtocol.{Frame, Schema, TestFixtures}

  defp fixture(name), do: TestFixtures.json!(name)

  describe "Schema rejects" do
    test "a body missing a required field" do
      body = Map.delete(fixture("task.start.req.json")["body"], "session_id")
      assert {:error, errors} = Schema.validate_body("task.start", :req, body)
      assert {"", {:required, "session_id"}} in errors
    end

    test "a field of the wrong type, with its pointer" do
      body = put_in(fixture("task.status.res.json")["body"], ["progress", "eta_s"], "soon")
      assert {:error, [{"/progress/eta_s", {:type, "integer"}}]} = Schema.validate_body("task.status", :res, body)

      body = Map.put(fixture("hello.req.rust.json")["body"], "sessions", ["ses_a", 7])
      assert {:error, [{_, {:one_of, :none_matched, errs}}]} = Schema.validate_body("hello", :req, body)
      assert {"/sessions/1", {:type, "string"}} in errs
    end

    test "a value outside an enum" do
      bad = put_in(fixture("error.res.json"), ["error", "code"], "nope")
      assert {:error, errors} = Schema.validate_frame(bad)
      assert [{"", {:one_of, :none_matched, errs}}] = errors
      assert Enum.any?(errs, &match?({"/error/code", {:enum, _}}, &1))

      body = Map.put(fixture("hello.req.rust.json")["body"], "start", "warm")
      assert {:error, _} = Schema.validate_body("hello", :req, body)
    end

    test "a body matching no oneOf branch" do
      body = Map.put(fixture("hello.req.rust.json")["body"], "role", "python")
      assert {:error, [{"", {:one_of, :none_matched, _}}]} = Schema.validate_body("hello", :req, body)
    end

    test "a body matching more than one oneOf branch" do
      node = %{"oneOf" => [%{"type" => "integer"}, %{"type" => "number"}]}
      assert {:error, [{"", {:one_of, {:matched, 2}}}]} = Schema.validate(node, 3)
      assert :ok = Schema.validate(node, 3.5)
    end

    test "a frame of a wrong kind, a wrong version or a missing id" do
      req = fixture("ping.req.json")
      assert {:error, _} = Schema.validate_frame(%{req | "kind" => "request"})
      assert {:error, _} = Schema.validate_frame(%{req | "v" => 2})
      assert {:error, _} = Schema.validate_frame(Map.delete(req, "id"))
      assert {:error, _} = Schema.validate_frame(Map.delete(fixture("ping.res.json"), "ok"))
    end

    test "an unknown type or a kind the type lacks" do
      assert {:error, [{"", {:unknown_type, "nope"}}]} = Schema.validate_body("nope", :req, %{})

      assert {:error, [{"", {:unknown_kind, "task.progress", "req"}}]} =
               Schema.validate_body("task.progress", :req, %{})

      assert {:error, [{"/body", {:unknown_type, "nope"}}]} =
               Schema.validate_message(%{fixture("ping.req.json") | "type" => "nope"})
    end

    test "unknown fields are allowed" do
      body = Map.put(fixture("task.start.req.json")["body"], "future_field", %{"x" => 1})
      assert :ok = Schema.validate_body("task.start", :req, body)
      assert :ok = Schema.validate_frame(Map.put(fixture("ping.req.json"), "trace", "t-1"))
    end

    test "integers written as whole floats count as integers, fractions do not" do
      assert :ok = Schema.validate(%{"type" => "integer"}, 3.0)
      assert {:error, _} = Schema.validate(%{"type" => "integer"}, 3.5)
    end
  end

  describe "Frame.decode rejects" do
    test "bad JSON and non-objects" do
      assert {:error, {:invalid_json, _}} = Frame.decode("{nope")
      assert {:error, {:bad_frame, :not_an_object}} = Frame.decode("[1]")
    end

    test "a wrong kind or version" do
      assert {:error, {:bad_frame, {:bad_kind, "request"}}} = Frame.decode(~s({"v":1,"kind":"request","id":"a"}))
      assert {:error, {:bad_frame, {:unsupported_version, 2}}} = Frame.decode(~s({"v":2,"kind":"ev"}))
      assert {:error, {:bad_frame, {:missing, "v"}}} = Frame.decode(~s({"kind":"ev"}))
    end

    test "missing or mistyped envelope fields" do
      assert {:error, {:bad_frame, {:missing, "id"}}} = Frame.decode(~s({"v":1,"kind":"req","type":"ping","body":{}}))
      assert {:error, {:bad_frame, {:missing, "body"}}} = Frame.decode(~s({"v":1,"kind":"ev","type":"x"}))
      assert {:error, {:bad_frame, {:bad_field, "body"}}} = Frame.decode(~s({"v":1,"kind":"ev","type":"x","body":[]}))
      assert {:error, {:bad_frame, {:bad_field, "ok"}}} = Frame.decode(~s({"v":1,"kind":"res","id":"a","ok":"yes"}))
      assert {:error, {:bad_frame, {:missing, "error"}}} = Frame.decode(~s({"v":1,"kind":"res","id":"a","ok":false}))

      assert {:error, {:bad_frame, {:bad_field, "error"}}} =
               Frame.decode(~s({"v":1,"kind":"res","id":"a","ok":false,"error":{"code":"busy"}}))
    end
  end

  describe "Frame builders" do
    test "build frames that encode, decode and validate" do
      for frame <- [
            Frame.req("r-1", "ping"),
            Frame.ok("r-1"),
            Frame.error("r-1", :busy, "try later"),
            Frame.ev("session.closed", %{"session_id" => "ses_a", "reason" => "closed"})
          ] do
        line = Frame.encode!(frame)
        assert {:ok, ^frame} = Frame.decode(line)
        assert :ok = Schema.validate_frame(frame)
      end
    end

    test "encode refuses a frame that breaks the envelope" do
      assert {:error, {:bad_frame, {:bad_field, "body"}}} = Frame.encode(Frame.req("r-1", "ping", nil))
      assert_raise ArgumentError, fn -> Frame.encode!(Frame.ev(nil)) end
    end
  end
end
