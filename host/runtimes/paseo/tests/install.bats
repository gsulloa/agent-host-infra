#!/usr/bin/env bats
# fetch-package.sh and install pin tests with a fake curl. No network access.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd)
	RUNTIME_DIR="$REPO_ROOT/host/runtimes/paseo"
	FETCH="$RUNTIME_DIR/lib/fetch-package.sh"
	command -v openssl >/dev/null 2>&1 || skip "openssl is required"
	TMPDIR_TEST=$(mktemp -d)
	mkdir -p "$TMPDIR_TEST/bin" "$TMPDIR_TEST/dest" "$TMPDIR_TEST/pkg/package"

	printf '{"name":"@getpaseo/cli","version":"9.9.9","dependencies":{"@getpaseo/server":"9.9.9"}}' \
		>"$TMPDIR_TEST/pkg/package/package.json"
	tar -czf "$TMPDIR_TEST/cli.tgz" -C "$TMPDIR_TEST/pkg" package
	CLI_SRI="sha512-$(openssl dgst -sha512 -binary "$TMPDIR_TEST/cli.tgz" | base64 | tr -d '\n')"
	SERVER_SRI=sha512-c2VydmVy
	printf '9.9.9 %s %s\n' "$CLI_SRI" "$SERVER_SRI" >"$TMPDIR_TEST/checksums"
	printf '{"dist":{"integrity":"%s"}}\n' "$SERVER_SRI" >"$TMPDIR_TEST/server.json"

	export CURL_LOG="$TMPDIR_TEST/curl.log"
	: >"$CURL_LOG"
	export FAKE_CLI_TGZ="$TMPDIR_TEST/cli.tgz"
	export FAKE_SERVER_JSON
	FAKE_SERVER_JSON=$(cat "$TMPDIR_TEST/server.json")
	cat >"$TMPDIR_TEST/bin/curl" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_LOG"
url=''
out=''
while [[ $# -gt 0 ]]; do
	case "$1" in
	https://*) url=$1 ;;
	-o)
		out=$2
		shift
		;;
	esac
	shift
done
if [[ "${FAKE_CURL_RC:-0}" -ne 0 ]]; then
	exit "$FAKE_CURL_RC"
fi
case "$url" in
*/@getpaseo/cli/-/cli-9.9.9.tgz) cp "$FAKE_CLI_TGZ" "$out" ;;
*/@getpaseo/server/9.9.9) printf '%s\n' "$FAKE_SERVER_JSON" ;;
*) exit 22 ;;
esac
FAKE
	chmod +x "$TMPDIR_TEST/bin/curl"
	export PATH="$TMPDIR_TEST/bin:$PATH"
}

teardown() {
	rm -rf "$TMPDIR_TEST"
}

fetch() {
	"$FETCH" --version "${1:-9.9.9}" --dest "$TMPDIR_TEST/dest" --checksums "$TMPDIR_TEST/checksums"
}

@test "verified tarball path is printed" {
	run fetch

	[ "$status" -eq 0 ]
	[ "$output" = "$TMPDIR_TEST/dest/getpaseo-cli-9.9.9.tgz" ]
	[ -f "$TMPDIR_TEST/dest/getpaseo-cli-9.9.9.tgz" ]
	grep -q 'https://registry.npmjs.org/@getpaseo/cli/-/cli-9.9.9.tgz' "$CURL_LOG"
	grep -q -- "--proto =https" "$CURL_LOG"
}

@test "tampered cli tarball is rejected and removed" {
	mkdir -p "$TMPDIR_TEST/other/package"
	printf '{"name":"other"}' >"$TMPDIR_TEST/other/package/package.json"
	tar -czf "$TMPDIR_TEST/other.tgz" -C "$TMPDIR_TEST/other" package
	export FAKE_CLI_TGZ="$TMPDIR_TEST/other.tgz"

	run ! fetch

	[[ "$output" == *'integrity mismatch for @getpaseo/cli'* ]]
	run ! test -e "$TMPDIR_TEST/dest/getpaseo-cli-9.9.9.tgz"
}

@test "server metadata mismatch is rejected" {
	export FAKE_SERVER_JSON='{"dist":{"integrity":"sha512-b3RoZXI="}}'

	run ! fetch

	[[ "$output" == *'@getpaseo/server'* ]]
	run ! test -e "$TMPDIR_TEST/dest/getpaseo-cli-9.9.9.tgz"
}

@test "cli that does not pin the same server version is rejected" {
	printf '{"name":"@getpaseo/cli","version":"9.9.9","dependencies":{"@getpaseo/server":"9.9.8"}}' \
		>"$TMPDIR_TEST/pkg/package/package.json"
	tar -czf "$TMPDIR_TEST/cli.tgz" -C "$TMPDIR_TEST/pkg" package
	cli_sri="sha512-$(openssl dgst -sha512 -binary "$TMPDIR_TEST/cli.tgz" | base64 | tr -d '\n')"
	printf '9.9.9 %s %s\n' "$cli_sri" "$SERVER_SRI" >"$TMPDIR_TEST/checksums"

	run ! fetch

	[[ "$output" == *'does not pin'* ]]
	run ! test -e "$TMPDIR_TEST/dest/getpaseo-cli-9.9.9.tgz"
}

@test "unpinned version is refused" {
	run ! fetch 9.9.8

	[[ "$output" == *'no pinned integrity'* ]]
	run ! test -s "$CURL_LOG"
}

@test "non exact versions are refused" {
	run ! fetch latest
	run ! fetch 0.22
	run ! fetch 0.22.3-nightly.1
}

@test "download failures fail closed" {
	export FAKE_CURL_RC=22

	run ! fetch

	run ! test -e "$TMPDIR_TEST/dest/getpaseo-cli-9.9.9.tgz"
}

@test "every pin line is well formed" {
	count=0
	while IFS= read -r line; do
		[[ -z "$line" || "$line" == \#* ]] && continue
		grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+ sha512-[A-Za-z0-9+/]{86}== sha512-[A-Za-z0-9+/]{86}==$' <<<"$line"
		count=$((count + 1))
	done <"$RUNTIME_DIR/checksums.txt"
	[ "$count" -ge 1 ]
}

@test "install only uses the verified tarball" {
	grep -q 'lib/fetch-package.sh' "$RUNTIME_DIR/install.sh"
	run ! grep -Eq 'npm install -g +"?@getpaseo' "$RUNTIME_DIR/install.sh"
}

@test "default version is pinned and consistent" {
	v=$(sed -n 's/^RUNTIME_DEFAULT_VERSION=//p' "$RUNTIME_DIR/manifest.env")

	[ "$v" = 0.22.3 ]
	grep -Eq "^${v//./\\.} sha512-[A-Za-z0-9+/]{86}== sha512-[A-Za-z0-9+/]{86}==$" "$RUNTIME_DIR/checksums.txt"
	grep -qx "PASEO_DEFAULT_VERSION=$v" "$REPO_ROOT/host/versions.env"
	grep -q "RUNTIME_VERSION=\${RUNTIME_VERSION:-$v}" "$RUNTIME_DIR/install.sh"
}
