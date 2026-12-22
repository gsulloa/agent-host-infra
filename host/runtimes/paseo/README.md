# Paseo runtime adapter

Paseo runs a local daemon (`paseo daemon run`) bound to `127.0.0.1:6767` with
relay enabled. The host has no ingress; clients reach it through relay pairing
or an SSM port-forward.

## Configuration written by `install.sh`

- `daemon.listen = 127.0.0.1:6767`
- `daemon.relay.enabled = true`
- `daemon.relay.requireProtectedSecurity = true`
- `daemon.hostnames = ["agent-host"]`
- `worktrees.root = /home/agent/worktrees`
- Password: `PASEO_PASSWORD` in the unit environment, sourced from the SSM
  secret `daemon_password` (materialized as `DAEMON_PASSWORD`).

`install.sh` never starts the unit; the provisioner enables and restarts it.

## Signals

| Source | Meaning |
| --- | --- |
| `paseo ls -g --background --json` | agents with `status == "running"` keep the host alive |
| `~/.paseo/daemon.log` (`ws_runtime_metrics`) | client requests in the last 120 s keep the host alive |

`activity.sh` ignores `client_heartbeat`, `ping` and `fetch_agents_request`.
Exit is always 0; broken CLI/log/parse yields `status=unknown`, `active=false`
so a broken adapter cannot pin the host on.

## [a verificar] against Paseo 0.15.4

- Exact location of `inboundSessionRequestTypesTop` and the log timestamp key.
  The parser accepts `.time`, `.ts` and `.timestamp`, and the field at the top
  level or under `.payload`/`.data`.
- `paseo daemon set-password` uses an interactive prompt only, and the bundled
  CLI does not read the password from the environment. For non-interactive
  provisioning the unit forwards `PASEO_PASSWORD`, which is the alternative
  documented by the CLI itself. If a future release accepts a flag or stdin,
  store the bcrypt hash and drop the environment fallback.
- `paseo schedule` is not used for idle shutdown; the core timer owns that
  decision. Do not add a Paseo schedule that competes with it.
- Pairing QR/link is sensitive: `connect.sh --info` intentionally omits it.

## Limitations

- Only `running` agents and client requests in the last 120 s count as Paseo
  activity. An SSM port-forward left open without traffic does not. For the
  other signals (setup lease, hold, pin) see `docs/operations.md`.

- Relay availability depends on Paseo's relay; there is no fallback ingress.
- The daemon log is rotated by the runtime, so very long idle periods may show
  `log_ok=false`. Running agents still keep the host alive.
- Only one runtime is active at a time.
