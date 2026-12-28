#!/usr/bin/env bats
# Hermetic tests of the gate tool installer, the version preflight and the
# working tree fingerprint: fake curl/uname/uv, no network, no real tools.
bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	FIX="$REPO_ROOT/tests/fixtures/gate"
	INSTALLER="$REPO_ROOT/host/core/bin/agent-host-gate-tools"
	TEST_TMP=$(mktemp -d)
	mkdir -p "$TEST_TMP/bin" "$TEST_TMP/prefix"
	for fake in curl uname; do cp "$FIX/$fake" "$TEST_TMP/bin/$fake"; done
	export GATE_FAKE_ASSETS="$TEST_TMP/assets"
	export GATE_FAKE_CURL_LOG="$TEST_TMP/curl.log" GATE_FAKE_UV_LOG="$TEST_TMP/uv.log"
	: >"$GATE_FAKE_CURL_LOG"
	: >"$GATE_FAKE_UV_LOG"
	python3 -I "$FIX/make_assets.py" "$GATE_FAKE_ASSETS" "$TEST_TMP/versions.env" "$TEST_TMP/lock.txt"
	export AGENT_HOST_GATE_VERSIONS="$TEST_TMP/versions.env" AGENT_HOST_GATE_CHECKOV_LOCK="$TEST_TMP/lock.txt"
	export PATH="$TEST_TMP/bin:$PATH"
	PREFIX="$TEST_TMP/prefix"
	unset GATE_FAKE_UNAME_S GATE_FAKE_UNAME_M STRICT
}
teardown() { rm -rf "$TEST_TMP"; }

@test "installs every tool with a verified hash and writes stamps" {
	run "$INSTALLER" install --prefix "$PREFIX"
	[ "$status" -eq 0 ]
	for tool in terraform tflint trivy shellcheck shfmt gitleaks bats checkov; do
		[ -e "$PREFIX/bin/$tool" ]
	done
	for tool in terraform tflint trivy shellcheck shfmt gitleaks bats uv checkov; do
		[ -s "$PREFIX/share/agent-host-gate/$tool.stamp" ]
	done
	[ -x "$PREFIX/libexec/agent-host-gate/uv" ]
	[ -d "$PREFIX/libexec/bats-core" ] && [ -d "$PREFIX/lib/bats-core" ]
	[[ "$(cat "$PREFIX/share/agent-host-gate/shfmt.stamp")" == "3.15.0 "*" LINUX_AMD64" ]]
	[ "$("$PREFIX/bin/shfmt")" = 'fake tool' ]
}

@test "a wrong hash aborts before installing that tool" {
	sed -i.bak "s/^GATE_SHFMT_SHA256_LINUX_AMD64=.*/GATE_SHFMT_SHA256_LINUX_AMD64=$(printf '0%.0s' {1..64})/" "$TEST_TMP/versions.env"
	run "$INSTALLER" install --prefix "$PREFIX"
	[ "$status" -ne 0 ]
	[[ "$output" == *'sha256 mismatch'* ]]
	run ! test -e "$PREFIX/bin/shfmt"
	run ! test -e "$PREFIX/share/agent-host-gate/shfmt.stamp"
	run ! test -e "$PREFIX/bin/checkov"
}

@test "a hash that is not 64 lowercase hex, latest or empty versions are rejected" {
	sed -i.bak 's/^GATE_TRIVY_SHA256_LINUX_AMD64=.*/GATE_TRIVY_SHA256_LINUX_AMD64=abc/' "$TEST_TMP/versions.env"
	run "$INSTALLER" install --prefix "$PREFIX"
	[ "$status" -ne 0 ]
	[[ "$output" == *'GATE_TRIVY_SHA256_LINUX_AMD64'* ]]
	[ ! -s "$GATE_FAKE_CURL_LOG" ]
	for bad in latest ''; do
		sed -i.bak "s/^GATE_TFLINT_VERSION=.*/GATE_TFLINT_VERSION=$bad/" "$TEST_TMP/versions.env"
		run "$INSTALLER" install --prefix "$PREFIX"
		[ "$status" -ne 0 ]
		[[ "$output" == *'GATE_TFLINT_VERSION'* ]]
	done
}

@test "a second run with valid stamps downloads nothing" {
	run "$INSTALLER" install --prefix "$PREFIX"
	[ "$status" -eq 0 ]
	[ -s "$GATE_FAKE_CURL_LOG" ]
	: >"$GATE_FAKE_CURL_LOG"
	: >"$GATE_FAKE_UV_LOG"
	run "$INSTALLER" install --prefix "$PREFIX"
	[ "$status" -eq 0 ]
	[ ! -s "$GATE_FAKE_CURL_LOG" ]
	[ ! -s "$GATE_FAKE_UV_LOG" ]
	[[ "$output" == *'already installed'* ]]
}

@test "an unsupported platform is a clear error and nothing is fetched" {
	export GATE_FAKE_UNAME_S=Darwin GATE_FAKE_UNAME_M=x86_64
	run "$INSTALLER" install --prefix "$PREFIX"
	[ "$status" -ne 0 ]
	[[ "$output" == *'unsupported platform Darwin/x86_64'* ]]
	[ ! -s "$GATE_FAKE_CURL_LOG" ]
}

@test "the prefix must be a non-empty absolute directory" {
	run "$INSTALLER" install --prefix ''
	[ "$status" -ne 0 ]
	[[ "$output" == *'empty'* ]]
	run "$INSTALLER" install --prefix relative/dir
	[ "$status" -ne 0 ]
	[[ "$output" == *'absolute'* ]]
	run "$INSTALLER" install --prefix $'/tmp/a\nb'
	[ "$status" -ne 0 ]
	run "$INSTALLER" install
	[ "$status" -eq 2 ]
	[ ! -s "$GATE_FAKE_CURL_LOG" ]
}

@test "checkov comes from the lock: hashes, no deps, wheels only, system python on Linux" {
	run "$INSTALLER" install --prefix "$PREFIX"
	[ "$status" -eq 0 ]
	grep -q -- '--require-hashes' "$GATE_FAKE_UV_LOG"
	grep -q -- '--no-deps' "$GATE_FAKE_UV_LOG"
	grep -q -- '--only-binary :all:' "$GATE_FAKE_UV_LOG"
	grep -q -- "-r $TEST_TMP/lock.txt" "$GATE_FAKE_UV_LOG"
	grep -q -- '--python /usr/bin/python3' "$GATE_FAKE_UV_LOG"
	grep -q 'UV_PYTHON_DOWNLOADS=never' "$GATE_FAKE_UV_LOG"
	run ! grep -q 'UV_NO_CONFIG=$' "$GATE_FAKE_UV_LOG"
	[ -L "$PREFIX/bin/checkov" ]
	[ "$("$PREFIX/bin/checkov")" = 3.4.19 ]
}

@test "a lock that does not pin the pinned checkov version is refused" {
	printf 'checkov==0.0.1 \\\n    --hash=sha256:%s\n' "$(printf 'a%.0s' {1..64})" >"$TEST_TMP/lock.txt"
	run "$INSTALLER" install --prefix "$PREFIX"
	[ "$status" -ne 0 ]
	[[ "$output" == *'checkov lock does not pin'* ]]
	run ! test -e "$PREFIX/bin/checkov"
}

# --- preflight ---------------------------------------------------------------

preflight_setup() {
	mkdir -p "$TEST_TMP/fakes" "$TEST_TMP/work"
	for tool in terraform tflint trivy checkov shellcheck shfmt gitleaks bats; do
		cp "$FIX/fake-tool" "$TEST_TMP/fakes/$tool"
	done
	printf '1.11.4\n' >"$TEST_TMP/work/.terraform-version"
	export GATE_VERSIONS_FILE="$TEST_TMP/versions.env"
	PF_PATH="$TEST_TMP/fakes:/usr/bin:/bin"
}

run_preflight() {
	cd "$TEST_TMP/work"
	run env PATH="$PF_PATH" bash "$REPO_ROOT/scripts/gate-preflight.sh"
}

@test "preflight passes when every tool matches its pin" {
	preflight_setup
	STRICT=1 run_preflight
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "preflight in strict mode fails with tool, found and pinned versions" {
	preflight_setup
	export FAKE_VERSION_SHELLCHECK=0.11.0
	STRICT=1 run_preflight
	[ "$status" -eq 1 ]
	[[ "$output" == *'ERROR: shellcheck encontrada 0.11.0, fijada 0.12.0'* ]]
	[[ "$output" == *'make gate-tools'* ]]
}

@test "preflight without strict only warns" {
	preflight_setup
	export FAKE_VERSION_TFLINT=0.1.0
	run_preflight
	[ "$status" -eq 0 ]
	[[ "$output" == *'AVISO: tflint encontrada 0.1.0, fijada 0.66.0'* ]]
}

@test "preflight in strict mode fails for an absent tool and a drifting .terraform-version" {
	preflight_setup
	rm "$TEST_TMP/fakes/gitleaks"
	STRICT=1 run_preflight
	[ "$status" -eq 1 ]
	[[ "$output" == *'gitleaks encontrada ausente, fijada 8.30.1'* ]]
	cp "$FIX/fake-tool" "$TEST_TMP/fakes/gitleaks"
	printf '1.12.0\n' >"$TEST_TMP/work/.terraform-version"
	STRICT=1 run_preflight
	[ "$status" -eq 1 ]
	[[ "$output" == *'.terraform-version'* ]]
}

@test "preflight reads the gitleaks banner, which has no leading v" {
	preflight_setup
	export FAKE_VERSION_GITLEAKS=9.9.9
	STRICT=1 run_preflight
	[[ "$output" == *'gitleaks encontrada 9.9.9, fijada 8.30.1'* ]]
}

# --- working tree fingerprint -------------------------------------------------

@test "the tree fingerprint changes only with tracked, untracked or modified content" {
	repo="$TEST_TMP/repo"
	mkdir -p "$repo"
	cd "$repo"
	git init -q
	git config user.email t@example.invalid
	git config user.name t
	printf 'ignored.out\n' >.gitignore
	printf 'one\n' >tracked.txt
	git add .
	git commit -qm init
	state() { bash "$REPO_ROOT/scripts/gate-tree-state.sh"; }
	base=$(state)
	[ "$(state)" = "$base" ]
	printf 'x\n' >ignored.out
	[ "$(state)" = "$base" ]
	printf 'two\n' >tracked.txt
	[ "$(state)" != "$base" ]
	git checkout -q tracked.txt
	[ "$(state)" = "$base" ]
	printf 'new\n' >untracked.txt
	with_new=$(state)
	[ "$with_new" != "$base" ]
	printf 'newer\n' >untracked.txt
	[ "$(state)" != "$with_new" ]
}

@test "the tree fingerprint is empty outside a Git work tree" {
	cd "$TEST_TMP"
	run bash "$REPO_ROOT/scripts/gate-tree-state.sh"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}
