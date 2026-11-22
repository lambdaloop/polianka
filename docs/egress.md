# Session network egress

Sessions without network access run the whole jcode session (daemon + tools) in
`bwrap --unshare-net`: an empty netns with only loopback. The only way out is
`Polianka.Egress`, an HTTP proxy on a Unix socket in the session run dir
(`<run_dir>/egress.sock`, mode 0600), bind-mounted into the sandbox. Inside, a
socat forwarder listens on `127.0.0.1:18080` and relays to the socket.

## Lead integration

1. Add `Polianka.Egress.Supervisor` to the application tree.
2. Before spawning the daemon: `{:ok, _} = Polianka.Egress.start_session(session: id, run_dir: run_dir, policy: policy, on_event: &publish/1)`
   (`:host_net` returns `:ignore`).
3. `{args, env, prelude} = Polianka.Egress.sandbox_args(policy, Polianka.Egress.sock_path(run_dir))`
4. In `Polianka.Sandbox` replace `--share-net` in `@flags` with `args`, add each
   env pair as `--setenv K V`, and wrap the command:
   `["--", "sh", "-c", prelude, "polianka-egress" | argv]`.

For the default policy and `sock = R/egress.sock`:

    bwrap args: --unshare-net --bind R/egress.sock R/egress.sock
    env:        HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy = http://127.0.0.1:18080
                NO_PROXY no_proxy = localhost,127.0.0.1,::1
    prelude:    /usr/bin/socat TCP-LISTEN:18080,bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:R/egress.sock 2>/dev/null &
                i=0; while [ $i -lt 100 ] && ! grep -q ':4688 00000000:0000 0A' /proc/net/tcp; do sleep 0.02; i=$((i+1)); done;
                exec "$@"

The socket is bound at its host path because bwrap cannot create a new mount
point (e.g. `/run/polianka-egress.sock`) under the read-only `--ro-bind / /` root.
The run dir must not itself be writable-bound in a way that lets tools replace
the socket with something else (they could only point it at themselves anyway).

## Policy

    %{mode: :allowlist | :allow_all | :host_net, allow: ["host", "*.suffix", "host:port"], defaults: true, port: 18080}

* `:allowlist` (default): `Policy.default_hosts/0` (provider and OAuth hosts found
  in jcode crates: api.anthropic.com, platform.claude.com, claude.ai,
  console.anthropic.com, api.openai.com, chatgpt.com, auth.openai.com,
  generativelanguage.googleapis.com, oauth2.googleapis.com, openrouter.ai,
  api.github.com, github.com) plus `:allow`. Bare entries allow 443/80 only.
  `*.x.com` matches subdomains, not `x.com`.
* `:allow_all`: network-on sessions through the proxy; any public host on
  443/80, each connection published as `:egress_allowed`; loopback, RFC1918,
  link-local, CGNAT targets denied (stops sessions reaching hub/host services).
* `:host_net`: `--share-net` as today, no proxy.

Events (`on_event`): `%{type: :egress_denied | :egress_allowed, session, host, port, reason, at}`.

Limits: request line/header line 8 KiB, head 32 KiB / 100 lines, head read
15 s, upstream connect 10 s, idle 300 s, 64 conns per session (503 beyond).

## jcode / reqwest

Workspace `reqwest` has the `system-proxy` feature, so clients honour
`HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY`/`NO_PROXY`; provider runtimes do not call
`.no_proxy()` (checked by the test). Clients that do (`sidecar.rs`,
`tool/session_http.rs`, `mcp/oauth.rs`, `gmail.rs`, `jev.rs`, telemetry,
voice, usage_recording) simply get no network in a no-net session.

## Gaps

* DNS does not work inside the netns; the proxy resolves names (fine for
  proxy-aware clients, others fail closed).
* UDP/QUIC/ICMP blocked entirely. No socks support (reqwest lacks `socks`).
* Allowlist is by name for CONNECT: an allowed name resolving to a private IP
  is still reached (only `:allow_all` checks addresses).
* Tools inside can also use the proxy, so they reach allowlisted hosts too
  (e.g. github.com). Trim `defaults: false` + explicit list if that matters.
* No TLS inspection: allowed host means any path on it.
