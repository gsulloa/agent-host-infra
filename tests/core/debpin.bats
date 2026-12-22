#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 TEST_TMP=$(mktemp -d)
 mkdir -p "$TEST_TMP/bin"
 export DPKG_CALLS="$TEST_TMP/dpkg-calls"
 cat > "$TEST_TMP/bin/dpkg" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$DPKG_CALLS"
[[ "$1" == --compare-versions ]] || exit 2
a=$2 op=$3 b=$4
[[ "$a" != "$b" ]] || { [[ "$op" == ge ]]; exit; }
top=$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -1)
[[ "$top" == "$a" ]]
FAKE
 chmod +x "$TEST_TMP/bin/dpkg"
 PIN=1:2.43.0-1ubuntu7.4
 source "$REPO_ROOT/host/core/lib/debpin.sh"
}
teardown() { rm -rf "$TEST_TMP"; }

@test "accepts the same upstream with an equal or newer revision" {
 PATH="$TEST_TMP/bin:$PATH"
 for v in 1:2.43.0-1ubuntu7.4 1:2.43.0-1ubuntu7.5 1:2.43.0-1ubuntu7.10 1:2.43.0-1ubuntu7.4.1 1:2.43.0-1ubuntu8; do
  debpin_satisfied "$v" "$PIN"
 done
}

@test "rejects older revisions, other upstreams or epochs and malformed values" {
 PATH="$TEST_TMP/bin:$PATH"
 for v in 1:2.43.0-1ubuntu7.3 1:2.43.0-1ubuntu7 1:2.43.1-1ubuntu1 1:2.45.0-1 1:2.42.0-1ubuntu9 2.43.0-1ubuntu7.5 '' --x '1:2.43.0-1ubuntu7.5;x' $'1:2.43.0-1ubuntu7.5\n' 12345:2.43.0-1 1:2.43.0~rc1-1 1:2.43.0-1ubuntu7.4~24.04; do
  run ! debpin_satisfied "$v" "$PIN"
 done
}

@test "does not call dpkg when the upstream differs" {
 PATH="$TEST_TMP/bin:$PATH"
 run ! debpin_satisfied 1:2.45.0-1 "$PIN"
 [ ! -s "$DPKG_CALLS" ]
}

@test "works with the real dpkg when available" {
 command -v dpkg >/dev/null || skip 'dpkg not installed'
 [ "$(command -v dpkg)" != "$TEST_TMP/bin/dpkg" ]
 debpin_satisfied 1:2.43.0-1ubuntu7.5 "$PIN"
 run ! debpin_satisfied 1:2.43.0-1ubuntu7.3 "$PIN"
 run ! debpin_satisfied 1:2.45.0-1 "$PIN"
 run ! debpin_satisfied 1:2.43.0~rc1-1 "$PIN"
 run ! debpin_satisfied 1:2.43.0-1ubuntu7.4~24.04 "$PIN"
}

@test "debpin_upstream normalises the epoch and requires a numeric upstream after stripping" {
 [ "$(debpin_upstream 1:2.43.0-1ubuntu7.4)" = 1:2.43.0 ]
 [ "$(debpin_upstream 2.43.0-1)" = 0:2.43.0 ]
 [ "$(debpin_upstream 01:2.43.0)" = 1:2.43.0 ]
 [ "$(debpin_upstream 1:2:3-1)" = 1:2:3 ]
 for v in 1:abc-1 1:-1 1:x2.43.0-1 1:.5-1; do
  run ! debpin_upstream "$v"
 done
}
