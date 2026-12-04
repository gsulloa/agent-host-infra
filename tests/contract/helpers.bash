#!/usr/bin/env bash
# Shared helpers for contract tests. No external bats libraries.

repo_root() {
	cd "$BATS_TEST_DIRNAME/../.." && pwd
}

make_tmpdir() {
	mktemp -d
}

# Create a bin dir with the fake Paseo CLI and a fake curl.
# Usage: fake_bin <dir> <ls-fixture> <connected> <curl-rc> <paseo-fail:0|1>
fake_bin() {
	local dir=$1 ls_fixture=$2 connected=$3 curl_rc=$4 paseo_fail=$5
	mkdir -p "$dir"
	if [[ "$paseo_fail" == "1" ]]; then
		cp "$REPO_ROOT/tests/fixtures/paseo/paseo-fail" "$dir/paseo"
	else
		cp "$REPO_ROOT/tests/fixtures/paseo/paseo" "$dir/paseo"
	fi
	cat >"$dir/curl" <<EOF
#!/usr/bin/env bash
exit ${curl_rc}
EOF
	chmod +x "$dir/paseo" "$dir/curl"
	export FAKE_PASEO_LS="$ls_fixture"
	export FAKE_PASEO_CONNECTED="$connected"
}
