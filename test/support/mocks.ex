defmodule Polianka.TestMocks do
  @moduledoc false
  # Mox mocks for the core/edge contracts (item 16): the behaviours live in lib/, the mocks only in tests.
end

Mox.defmock(Polianka.EventStoreMock, for: Polianka.EventStore.Behaviour)
Mox.defmock(Polianka.LedgerStoreMock, for: Polianka.LedgerStore)
Mox.defmock(Polianka.EdgeLinkMock, for: Polianka.EdgeLink.Adapter)
