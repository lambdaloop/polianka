import Config

# Every jcode daemon the edge launches runs in the kernel sandbox (bwrap +
# Landlock via priv/bin/polianka-exec); the per-call tool gate is off then.
config :polianka, sandbox: true, egress: false

# J39: a child session (not manager/root) never starts unsandboxed
config :polianka, require_child_sandbox: true

# J45: an unsandboxed session needs a jcode build with session_tool_gate
config :polianka, require_tool_gate: true
