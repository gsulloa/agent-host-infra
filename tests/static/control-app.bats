#!/usr/bin/env bats
# Control app: API behaviour (stubbed SDK), static invariants and Terraform
# guard rails. Hermetic: no AWS, no network.

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

@test "control handler tests pass and leave no bytecode behind" {
	PYTHONDONTWRITEBYTECODE=1 run python3 tests/static/control_handler_test.py
	[ "$status" -eq 0 ]
	[ ! -d lambda/control/__pycache__ ]
}

@test "control lambda sources parse" {
	run python3 -B -c "import ast,sys; [ast.parse(open(f).read()) for f in sys.argv[1:]]" lambda/control/*.py
	[ "$status" -eq 0 ]
}

@test "control code cannot run arbitrary commands or destroy resources" {
	run grep -rniE 'AWS-RunShellScript|TerminateInstances|DeleteTags|delete_tags' lambda/control --include='*.py'
	[ "$status" -eq 1 ]
}

@test "control auth compares in constant time and uses the host-only cookie prefix" {
	grep -q 'hmac.compare_digest' lambda/control/auth.py
	grep -q '__Host-' lambda/control/auth.py
}

@test "index.html has no inline script, style, handlers or external resources" {
	f=lambda/control/static/index.html
	[ "$(grep '<script' "$f" | grep -vc 'src=')" -eq 0 ]
	run grep -E '\sstyle=|\son[a-z]+=|https?://' "$f"
	[ "$status" -eq 1 ]
	grep -q 'apple-touch-icon' "$f"
	grep -q 'rel="manifest"' "$f"
}

@test "app.js avoids HTML injection sinks, web storage and external hosts" {
	run grep -nE 'innerHTML|outerHTML|insertAdjacentHTML|eval\(|new Function|document\.write|localStorage|sessionStorage|indexedDB|https?://' lambda/control/static/app.js
	[ "$status" -eq 1 ]
}

@test "manifest is installable with a start shortcut" {
	f=lambda/control/static/manifest.webmanifest
	jq -e '.display == "standalone" and .start_url == "/" and .scope == "/" and .id == "/"' "$f"
	jq -e '[.icons[] | select(.sizes == "192x192" and .purpose == "any")] | length == 1' "$f"
	jq -e '[.icons[] | select(.sizes == "512x512" and .purpose == "any")] | length == 1' "$f"
	jq -e '[.icons[] | select(.sizes == "512x512" and .purpose == "maskable")] | length == 1' "$f"
	jq -e '.shortcuts[0].url == "/#start"' "$f"
}

@test "icons exist with the declared dimensions" {
	run python3 -I -B - <<'PY'
import struct
from pathlib import Path

base = Path("lambda/control/static/icons")
for name, size in (("icon-192.png", 192), ("icon-512.png", 512),
                   ("maskable-512.png", 512), ("apple-touch-icon-180.png", 180)):
    data = (base / name).read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", name
    assert struct.unpack(">II", data[16:24]) == (size, size), name
PY
	[ "$status" -eq 0 ]
}

@test "committed icons are what the generator produces" {
	tmp=$(mktemp -d)
	python3 -B scripts/gen-control-icons.py --out "$tmp" >/dev/null
	# Compare decoded pixels: compressed bytes may differ between zlib builds.
	run python3 -I -B - "$tmp" <<'PY'
import struct
import sys
import zlib
from pathlib import Path


def decode(path):
    data = path.read_bytes()
    pos, idat, header = 8, b"", b""
    while pos < len(data):
        (length,) = struct.unpack(">I", data[pos:pos + 4])
        kind = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + length]
        if kind == b"IHDR":
            header = body
        elif kind == b"IDAT":
            idat += body
        pos += 12 + length
    return header, zlib.decompress(idat)


generated = Path(sys.argv[1])
for committed in sorted(Path("lambda/control/static/icons").glob("*.png")):
    assert decode(committed) == decode(generated / committed.name), committed.name
PY
	rm -rf "$tmp"
	[ "$status" -eq 0 ]
}

@test "service worker never caches the API and matches the app version" {
	grep -q '/api/' lambda/control/static/sw.js
	version=$(sed -n 's/^APP_VERSION = "\(.*\)"/\1/p' lambda/control/app.py)
	grep -q "const CACHE = \"ah-v${version}\";" lambda/control/static/sw.js
}
