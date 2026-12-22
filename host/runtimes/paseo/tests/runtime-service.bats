#!/usr/bin/env bats
# Runtime unit and pre-stop tests. No bats-support/bats-assert dependencies.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd)
	RUNTIME_DIR="$REPO_ROOT/host/runtimes/paseo"
	FAKE_SRC="$REPO_ROOT/tests/fixtures/paseo"
	TMPDIR_TEST=$(mktemp -d)
	mkdir -p "$TMPDIR_TEST/bin" "$TMPDIR_TEST/home"
	cp "$FAKE_SRC/paseo" "$TMPDIR_TEST/bin/paseo"
	export PASEO_HOME="$TMPDIR_TEST/home"
	export RUNUSER_LOG="$TMPDIR_TEST/runuser.log"
	: >"$RUNUSER_LOG"
}

teardown() {
	rm -rf "$TMPDIR_TEST"
}

@test "pre-stop runs the CLI as the agent user when root" {
	cat >"$TMPDIR_TEST/bin/id" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
-u) echo 0 ;;
"-u agent") echo 1001 ;;
*) exit 1 ;;
esac
FAKE
	cat >"$TMPDIR_TEST/bin/runuser" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$RUNUSER_LOG"
while [[ $# -gt 0 && "$1" != -- ]]; do shift; done
shift
exec "$@"
FAKE
	chmod +x "$TMPDIR_TEST/bin/id" "$TMPDIR_TEST/bin/runuser"

	PATH="$TMPDIR_TEST/bin:$PATH" run "$RUNTIME_DIR/pre-stop.sh"

	[ "$status" -eq 0 ]
	grep -q 'paseo daemon stop --home' "$RUNUSER_LOG"
}

@test "pre-stop tolerates a missing CLI" {
	mkdir -p "$TMPDIR_TEST/empty"

	PATH="$TMPDIR_TEST/empty:/usr/bin:/bin" run "$RUNTIME_DIR/pre-stop.sh"

	[ "$status" -eq 0 ]
}
