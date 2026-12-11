# Tests

Run with `bats` (not installed in every environment; the gate prints an
`AVISO` when it is missing). Tests are hermetic: no AWS, no root, no network.

```sh
bats -r tests                      # all tests
bats tests/core                    # idle watcher + secrets + data mounting
bats tests/cli                     # literal config and precedence
bats tests/contract                # every runtime adapter
bats tests/static                  # repo invariants
bats host/runtimes/paseo/tests     # Paseo adapter fixtures
make runtime-check                 # contract tests only
```

## What is covered

- `tests/core/idle-check.bats`: active, idle shutdown, unknown/invalid JSON,
  adapter timeout, restart after three failures, boot grace, pin, hold, max
  uptime, T-5 warning once, concurrent-run lock. Uses
  `tests/fixtures/runtime-fake` and fake `systemctl`/`wall`; the test creates a
  fake `timeout` itself.
- `tests/core/mount-data.bats`: delayed/missing attachment, bounded retries,
  block identity/root ancestry, aliases, ambiguity, signatures/partitions/busy
  disks, probe failure, UUID mounting, idempotency, dry-run and stale fstab.
  Already mounted volumes recover missing fstab/state after interruption, refuse
  conflicting fstab even in dry-run, and never remount or reformat.
  The Python fake journals every command and never accesses real devices.
- `tests/cli/config.bats`: fake AWS argv verifies file/env/default precedence,
  empty env, tunnel overrides, literal parsing, key allowlist and timeouts.
  Numeric payloads for both arithmetic inputs are rejected before AWS, with
  syntax/range validation, decimal normalization and empty/env/file coverage.
- `tests/core/secrets.bats`: env materialization, `REPLACE_ME` skip, `0600`,
  no values in output, clear failure without a runtime.
- `tests/contract/runtime-contract.bats`: manifest keys, executable scripts and
  shebangs, activity JSON contract and degradation, `connect --info` secrecy,
  health success/failure, persistent mount dependencies/guard/lifetime and
  preserved unit hardening, `shellcheck`.
- `tests/static/repo-invariants.bats`: no runtime name in generic layers, no
  ingress, cloud-init size, sshd hardening, idle template keys, untracked
  generated/secret files, executable entrypoints, no AWS access keys. Source
  scanning excludes provider caches and still catches real generic-layer code;
  the two daemon-log fixtures must be tracked (stage them before the gate).
- `tests/static/remote-start.bats`: the start handler returns `401` before any
  EC2 call and the token/URL configuration stays start-only.
- `host/runtimes/paseo/tests`: fixture-driven activity and health/connect tests.

## Fixtures

- `tests/fixtures/runtime-fake`: env-controlled adapter for core tests.
- `tests/fixtures/paseo/{paseo,paseo-fail}`: fake CLI.
- `tests/fixtures/bin/{aws,systemctl,wall}`: minimal fakes.
- `host/runtimes/paseo/fixtures`: anonymized `paseo ls` and daemon-log windows.

## Not covered here

Real AWS behavior needs a human: apply, SSM timing, idle poweroff, DLM
snapshots, SNS delivery, Function URL 401/405, nmap (zero ingress) and pairing.
See the acceptance table in the plan and `docs/operations.md`.
