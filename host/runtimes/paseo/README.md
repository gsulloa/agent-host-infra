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

Paseo emits `ws_runtime_metrics` every 30 s as pino JSON (`time` in epoch
milliseconds). `inboundSessionRequestTypesTop` is an array of `[type, count]`
pairs, not an object; the parser also accepts an object for older samples.
Lines without a usable timestamp never count.

`activity.sh` ignores `client_heartbeat`, `ping`, `fetch_agents_request` and
`usage.list_reports.request`.
Exit is always 0; broken CLI/log/parse yields `status=unknown`, `active=false`
so a broken adapter cannot pin the host on.

## Local IPC (0.22+)

Since 0.22 the daemon serves local CLI calls (`ls`, `status`, `daemon stop`,
`daemon pair`) only on a private owner socket under `$XDG_RUNTIME_DIR/paseo`,
published in `~/.paseo/worker-owner-endpoint.json`. With `PrivateTmp=true` and no
`XDG_RUNTIME_DIR` the socket would live in the unit's private `/tmp`, invisible
to the probes. `runtime.service` therefore sets `RuntimeDirectory=agent-host-runtime`
(0700, owned by `agent`) and `XDG_RUNTIME_DIR=/run/agent-host-runtime`; the
sandbox (`PrivateTmp`, `ProtectSystem`, `NoNewPrivileges`) is not relaxed. The
socket is 0600 and lives on tmpfs.

`activity.sh` and `pre-stop.sh` run as root from the watcher; they run the CLI as
`agent` through `runuser` so no root-owned files appear in `~/.paseo`.
TCP connections to `127.0.0.1:6767` (SSM tunnel) require the daemon password;
`/api/health` stays exempt.

## Source verification and host evidence

- Verified in code: log shape and timestamp (see Signals), `PASEO_PASSWORD`
  from the environment (empty means no password), the CLI flags used by the
  adapter and the owner socket path.
- Host evidence on 2026-12-29 showed `usage.list_reports.request` roughly every
  five minutes with zero running agents, no shell sessions, hold or pin. Counting
  these usage queries reset the 30-minute idle timer. The default exclusion now
  covers this periodic polling. The anonymized
  `fixtures/daemon-log-0.22.3-host-idle-usage.jsonl` sample normalizes timestamps
  to the test window and covers this case with idle and running agents.
- The remaining host scenarios below still require operational verification.
- `paseo daemon set-password` still needs a TTY. For non-interactive
  provisioning the unit forwards `PASEO_PASSWORD`.
- `paseo schedule` is not used for idle shutdown; the core timer owns that
  decision. Do not add a Paseo schedule that competes with it.
- Pairing QR/link is sensitive: `connect.sh --info` intentionally omits it.
- Since 0.19 history and queues live in `~/.paseo/paseo.db`; 0.15.x cannot read it.

## Package integrity

`install.sh` installs only a tarball verified by `lib/fetch-package.sh` against
`checksums.txt` (npm `dist.integrity`, SRI sha512, for `@getpaseo/cli` and
`@getpaseo/server`; the packages are architecture independent). An unpinned
version fails closed. To add a version, append a line with both integrities (see
the header of `checksums.txt` and "Upgrade the runtime version" in
`docs/operations.md`). Only the CLI and the server are pinned; transitive
dependencies are resolved by npm under the registry's own integrity.

## Upgrade verification on the host

Human steps after an authorized deployment. Do not paste passwords, pairing
links, QR codes, instance IDs, ARNs or account IDs into issues or PRs.

S0. Before provisioning (workstation): `make up`, `make status`,
`make hold ARGS=2h`, `make ssh`; on the host check there are no running agents:

```sh
sudo -u agent -H env PASEO_HOME=/home/agent/.paseo paseo ls -g --background --json | jq '[.[] | select(.status=="running")] | length'   # must be 0
```

Then `exit` and `make provision` (expect `installed paseo 0.22.3`).

S1. Service, version and IPC (`make ssh`):

```sh
paseo --version                                            # 0.22.3
sudo systemctl is-active agent-host-runtime                # active
sudo systemctl cat agent-host-runtime | grep -E '^(PrivateTmp|RuntimeDirectory|RuntimeDirectoryMode|Environment=XDG_RUNTIME_DIR)'
sudo ls -la /run/agent-host-runtime/paseo/                 # owner-*.sock srw------- agent
sudo jq -r .ownerEndpoint /home/agent/.paseo/worker-owner-endpoint.json
sudo stat -c '%U %a %n' /home/agent/.paseo/cli-client-id /home/agent/.paseo/paseo.db   # owner agent
sudo -u agent /opt/agent-host/runtime/health.sh && echo healthy
sudo /opt/agent-host/runtime/activity.sh | jq -c '{status, active, signals}'   # status ok, cli_ok and log_ok true
```

From the local app, the paired host should reconnect over relay without
re-pairing. If it asks to pair, run `make connect` (QR over a trusted channel).

Sampling helper (paste in the host shell):

```sh
sample() {
  date -u +%FT%TZ
  sudo tail -n 400 /home/agent/.paseo/daemon.log | grep -F ws_runtime_metrics |
    jq -c '{time, daemonVersion, inboundSessionRequestTypesTop}' | tail -n 6
  sudo /opt/agent-host/runtime/activity.sh | jq -c '{active, signals}'
}
```

S2. Scenarios (note the time of each, wait, then run `sample`):

| Scenario | Setup | Wait | Expected |
| --- | --- | --- | --- |
| S2a no clients | close the app on every device, no running agents | 3 min | `active:false`, `recent_client_requests:0`, `cli_ok:true`, `log_ok:true`; empty `inboundSessionRequestTypesTop` |
| S2b idle app | app connected, untouched | 3 min | by design `active:false`. Record every non-excluded request type that appears |
| S2c interacting app | open a chat, send a message | 1 min | `recent_client_requests > 0`, `active:true` |
| S2d running agent | start a long task (for example `sleep 600`) and close the app | 2 min | `running_agents >= 1`, `active:true` |

In S2d also run `sudo jq -c '{decision, reason, idle_seconds, runtime_reasons}' /var/lib/agent-host/state.json`
twice, 2 min apart: `idle_seconds` near 0 and `runtime_reasons` with `running_agents:1`.

S3. End-to-end idle shutdown: stop agents, close the app, remove the hold
(`sudo rm -f /var/lib/agent-host/hold-until`), exit. From the workstation run
`make logs ARGS=idle` every ~10 min. Expect the T-5 warning near minute 25 and
the stop near minute 30 (`make status` shows `stopped`). If S2b showed activity
while idle, run this with the app closed and treat the finding as below.

S4. Next boot: `make up` reports `healthy`; `make logs ARGS=runtime` shows no
`owner IPC` or `PASEO_PASSWORD` errors.

If samples differ from the fixtures, open a follow-up PR: adjust
`lib/client-requests.sh` for a different shape; add periodic non-excluded types
seen in S2b to the default `exclude` (and this README) with a fixture line and a
negative test, but never exclude types that reflect user actions.

### Updating fixtures from host samples

```sh
sudo tail -n 400 /home/agent/.paseo/daemon.log | grep -F ws_runtime_metrics |
  jq -c '{level, time, daemonVersion, msg, inboundSessionRequestTypesTop}' > sample.jsonl
# rebase the times onto the test window (CLIENT_REQUESTS_NOW=1700000100):
base=$(head -n1 sample.jsonl | jq .time)
jq -c --argjson base "$base" '.time = (.time - $base + 1700000010000)' sample.jsonl
```

Save as `fixtures/daemon-log-<version>-host-<scenario>.jsonl`, check by hand that
it has no IDs or names, and add a test with the expected total.

## Limitations

- Only `running` agents and client requests in the last 120 s count as Paseo
  activity. An SSM port-forward left open without traffic does not. For the
  other signals (setup lease, hold, pin) see `docs/operations.md`.

- Relay availability depends on Paseo's relay; there is no fallback ingress.
- The daemon log is rotated by the runtime, so very long idle periods may show
  `log_ok=false`. Running agents still keep the host alive.
- Only one runtime is active at a time.

## Handoff

`handoff.sh` is the optional adapter behind `make handoff` (contract in
`docs/runtimes.md`). Run as `agent` against the local owner socket, it uses only:

- `paseo workspace create --isolation worktree --mode checkout-branch --branch <b> --path <clone> --title <t> --json`
- `paseo run --workspace <id> --no-wait --title <t> --json [--provider <p>] -- <prompt>`

The prompt comes from stdin and is passed after `--` so a briefing that starts
with a dash is not read as an option. The adapter never reads the daemon
password and never calls `daemon pair`, `pair` or `host add`. With `checkout-branch`
Paseo reuses an existing local branch as is and creates another branch name when
the requested one is checked out elsewhere, so the core helper refuses branches
in use before calling the adapter. Verify on the host with `paseo ls -g --json`
(the agent should be listed) and `git -C ~/worktrees/<owner>/<repo> worktree list`.
Paseo's managed worktree root is also `~/worktrees`; check during acceptance that
the clone layout and Paseo's own worktrees do not collide. The commands are
checked against Paseo 0.22.x; re-check them when upgrading.

