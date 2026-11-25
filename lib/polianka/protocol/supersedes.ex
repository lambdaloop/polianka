defmodule Polianka.Protocol.Supersedes do
  @moduledoc """
  Event types a newer event of the same key replaces (spec 22, storage compaction). `key/1` is the
  column that, with the topic and type, identifies the series: a row is superseded when a newer row
  of the same (topic, key, type) exists. Hand-written, since `Generated` is built from the priv schemas.
  """
  @registry %{"node.snapshot" => :node}

  def registry, do: @registry
  def types, do: Map.keys(@registry)
  def key(type), do: Map.fetch!(@registry, type)
end
