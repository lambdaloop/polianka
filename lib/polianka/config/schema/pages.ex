defmodule Polianka.Config.Schema.Pages do
  @moduledoc "Declared config keys: the machine agent, its pages endpoint and the topic-home pages."
  alias Polianka.Config.Schema.Key

  @entries [
    {:machine_agent, :bool, false, :features, [:global, :user],
     "start the machine agent (releases, sandboxes) under the edge supervisor (never on a POLIANKA_ROLE=topic node)"},
    {:machine_pages, :bool, false, :features, [:global, :user],
     "the machine agent serves session pages of its homed topics (`Polianka.Machine.Pages`), off under :records_rollback"},
    {:machine_topics_dir, :any, nil, :paths, [:global, :user],
     "topics dir the machine pages scan for homed topics (default POLIANKA_TOPICS_DIR, else the topic node's)"},
    {:machine_pages_call_ms, :ms, 2_000, :timeouts, [:global, :user],
     "how long one machine pages call into a topic node (its cli.sock) may take"},
    {:machine_pages_hint_ms, :ms, 100, :intervals, [:global, :user],
     "how often the machine pages readers check homed topics for change hints"},
    {:machine_pages_serves_ms, :ms, 1_000, :intervals, [:global, :user],
     "how long a machine pages `serves?/1` answer is cached"},
    {:machine_pages_address_ttl_ms, :ms, 20_000, :timeouts, [:global, :user],
     "how old the published page_address file may be before a topic node ignores it"},
    {:machine_pages_port, :int, 4410, :misc, [:global, :user], "port the machine pages endpoint listens on"},
    {:home_cookie_key, :any, nil, :misc, [:deploy],
     "cookie key every paired machine shares so a hub session cookie verifies on the machine pages (default the hub endpoint's secret)"},
    {:page_pull_ms, :ms, 2_000, :intervals, [:global, :user], "how often a page cursor pulls its views"},
    {:page_store, :module, nil, :misc, [:global],
     "records store the topic-home pages read (default the topic store)"},
    {:page_address, :any, nil, :misc, [:global, :user],
     "address a topic node's pages reconciler publishes (default the machine agent's, else this endpoint's url)"},
    {:page_message_mod, :module, Polianka.Records.Message, :misc, [:global],
     "module the pages send messages through (default Polianka.Records.Message)"},
    {:page_allowed_logins, :list, [], :misc, [:global, :user], "tailnet logins allowed on the machine pages"},
    {:page_hub_url, :any, nil, :misc, [:global, :user],
     "the hub's url: machine pages send logins and unserved pages there (nil: answer 404)"},
    {:page_hub_store, :module, Polianka.EventStore, :misc, [:global],
     "store the home redirect reads switches from (default the event store)"},
    {:page_topic, :any, nil, :misc, [:global, :user],
     "topic this node is home of (default the topic node's id, nil on the hub)"},
    {:tailscale_whois, :any, nil, :misc, [:global],
     "{module, function} taking the conn and returning the tailnet login (default the tailscale-user-login header)"}
  ]

  @doc "The `%Key{}` declarations of this module."
  def keys, do: Enum.map(@entries, &Key.new/1)
end
