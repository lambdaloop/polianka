defmodule Polianka.OptsTest do
  use ExUnit.Case, async: true

  alias Polianka.{Jobs, Opts}

  @schema [max: [type: :pos_integer, default: 2], queue: [type: :non_neg_integer, default: 32]]

  test "validate! returns the validated opts and applies defaults" do
    opts = Opts.validate!([], @schema)
    assert opts[:max] == 2
    assert opts[:queue] == 32
  end

  test "a wrong type or an unknown key raises, naming the option" do
    assert_raise NimbleOptions.ValidationError, ~r/:max/, fn -> Opts.validate!([max: "two"], @schema) end
    assert_raise NimbleOptions.ValidationError, ~r/:queu/, fn -> Opts.validate!([queu: 3], @schema) end
    assert_raise ArgumentError, ~r/keyword list/, fn -> Opts.validate!(:nope, @schema) end
  end

  test "Jobs.init requires :node and rejects a bad tail_ms" do
    assert_raise NimbleOptions.ValidationError, ~r/:node/, fn -> Jobs.init(emit: fn _, _, _, _ -> :ok end) end
    assert_raise NimbleOptions.ValidationError, ~r/:tail_ms/, fn -> Jobs.init(node: "n", tail_ms: "soon") end
  end
end
