#!/usr/bin/env bash
# Download the pinned @getpaseo/cli tarball and verify it before installation.
#
# Usage: fetch-package.sh --version X.Y.Z --dest DIR [--checksums FILE]
#
# Prints the verified tarball path. Exits non-zero, leaving no unverified
# tarball behind, when the version is not pinned, a download fails or an
# integrity does not match. The CLI tarball is hashed locally. The server pin is
# compared with the registry metadata; npm then enforces that integrity when it
# installs the exact @getpaseo/server dependency declared by the CLI.

set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
registry=https://registry.npmjs.org
version=''
dest=''
checksums="${script_dir}/../checksums.txt"

die() {
	printf 'fetch-package: %s\n' "$1" >&2
	exit 1
}

while [[ $# -gt 0 ]]; do
	case "$1" in
	--version)
		version=${2:-}
		shift 2
		;;
	--dest)
		dest=${2:-}
		shift 2
		;;
	--checksums)
		checksums=${2:-}
		shift 2
		;;
	*)
		die "unknown argument: $1"
		;;
	esac
done

[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'version must be an exact x.y.z'
[[ -n "$dest" && -d "$dest" ]] || die 'destination directory is missing'
[[ -r "$checksums" ]] || die 'checksums file is missing'
for tool in curl jq openssl base64 tar; do
	command -v "$tool" >/dev/null 2>&1 || die "${tool} is required"
done

cli_pin=''
server_pin=''
read -r cli_pin server_pin < <(awk -v v="$version" '$1 == v { print $2, $3; exit }' "$checksums") || true
[[ "$cli_pin" == sha512-* && "$server_pin" == sha512-* ]] ||
	die "no pinned integrity for paseo ${version}; add it to checksums.txt"

sri_sha512() {
	printf 'sha512-%s' "$(openssl dgst -sha512 -binary "$1" | base64 | tr -d '\n')"
}

tarball="${dest}/getpaseo-cli-${version}.tgz"
fail() {
	rm -f "$tarball"
	die "$1"
}

rm -f "$tarball"
curl -fsSL --proto '=https' "${registry}/@getpaseo/cli/-/cli-${version}.tgz" -o "$tarball" ||
	fail "download of @getpaseo/cli ${version} failed"
[[ "$(sri_sha512 "$tarball")" == "$cli_pin" ]] ||
	fail "integrity mismatch for @getpaseo/cli ${version}"

server_meta=$(curl -fsSL --proto '=https' "${registry}/@getpaseo/server/${version}") ||
	fail "metadata download of @getpaseo/server ${version} failed"
[[ "$(jq -r '.dist.integrity // empty' <<<"$server_meta" 2>/dev/null || true)" == "$server_pin" ]] ||
	fail "integrity mismatch for @getpaseo/server ${version}"

# The server pin only protects the install if the CLI depends on exactly it.
server_dep=$(tar -xzOf "$tarball" package/package.json 2>/dev/null |
	jq -r '.dependencies["@getpaseo/server"] // empty' 2>/dev/null || true)
[[ "$server_dep" == "$version" ]] ||
	fail "@getpaseo/cli ${version} does not pin @getpaseo/server ${version}"

printf '%s\n' "$tarball"
