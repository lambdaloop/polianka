import Config

# Every jcode daemon the edge launches runs in the kernel sandbox (bwrap +
# Landlock via priv/bin/polianka-exec); the per-call tool gate is off then.
config :polianka, sandbox: true, egress: false
