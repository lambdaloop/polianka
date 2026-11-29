defmodule Polianka.ConfigSchemaRefreshTest do
  use ExUnit.Case, async: false

  alias Polianka.Config.Schema

  test "an index cached for other code is rebuilt, so a key from a hot-loaded schema module is found" do
    :persistent_term.put({Schema, :index}, {[:older_code], %{}})
    assert %{name: :effort_defaults} = Schema.get(:effort_defaults)
    assert Schema.get(:effort_defaults)
    assert Schema.get(:no_such_key_at_all) == nil
  end

  test "a lookup of an unknown key does not rebuild the index" do
    Schema.get(:effort_defaults)
    {fp, idx} = :persistent_term.get({Schema, :index})
    :persistent_term.put({Schema, :index}, {fp, Map.delete(idx, :effort_defaults)})

    # the current fingerprint is trusted: the missing key stays missing, nothing is rebuilt per lookup
    assert Schema.get(:effort_defaults) == nil
    :persistent_term.put({Schema, :index}, {[:older_code], %{}})
    assert Schema.get(:effort_defaults)
  end
end
