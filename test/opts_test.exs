defmodule Polianka.OptsTest do
  use ExUnit.Case, async: true

  alias Polianka.{Admission, Jobs, Opts}

  test "validate! returns the validated opts and applies defaults" do
    opts = Opts.validate!([], Admission.opts_schema())
    assert opts[:max] == 2
    assert opts[:queue] == 32
    assert opts[:cool_min] == 5_000
    assert opts[:cool_max] == 30_000
  end

  test "a wrong type or an unknown key raises, naming the option" do
    assert_raise NimbleOptions.ValidationError, ~r/:max/, fn -> Opts.validate!([max: "two"], Admission.opts_schema()) end
    assert_raise NimbleOptions.ValidationError, ~r/:queu/, fn -> Opts.validate!([queu: 3], Admission.opts_schema()) end
    assert_raise ArgumentError, ~r/keyword list/, fn -> Opts.validate!(:nope, Admission.opts_schema()) end
  end

  test "Admission.init rejects a bad option and accepts the options callers use" do
    assert {:ok, _} = Admission.init(max: 1, queue: 1)
    assert_raise NimbleOptions.ValidationError, ~r/:max/, fn -> Admission.init(max: 0) end
  end

  test "Jobs.init requires :node and rejects a bad tail_ms" do
    assert_raise NimbleOptions.ValidationError, ~r/:node/, fn -> Jobs.init(emit: fn _, _, _, _ -> :ok end) end
    assert_raise NimbleOptions.ValidationError, ~r/:tail_ms/, fn -> Jobs.init(node: "n", tail_ms: "soon") end
  end
end
