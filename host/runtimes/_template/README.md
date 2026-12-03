# Runtime template

Copy this directory to `host/runtimes/<name>/` and rename `RUNTIME_NAME` to
match. The contract test (`tests/contract/runtime-contract.bats`) runs against
every directory, including this one, so keep the stubs valid.

## Checklist

1. Fill `manifest.env`. `RUNTIME_ARCHS` must include `arm64`.
2. Implement `install.sh` (idempotent, root, version from `RUNTIME_VERSION`),
   `uninstall.sh` (never delete state) and `upgrade.sh` (state-preserving).
3. Set `runtime.service`: `User=agent`, restart on failure, stop timeout.
4. Implement `health.sh` (exit 0 healthy, <5 s) and `activity.sh` (valid JSON,
   exit 0 always, status `ok` or `unknown`).
5. Implement `pre-stop.sh` (<60 s, idempotent) and `connect.sh` (`--info` must
   not print tokens, passwords, links or QR payloads).
6. Add fixtures and tests under `tests/`, then run
   `bats tests/contract/runtime-contract.bats` and `shellcheck` on the scripts.
7. Document the signals and any `[a verificar]` assumptions in a README.

The core reads only `manifest.env` and the scripts above; it never embeds a
runtime name.
