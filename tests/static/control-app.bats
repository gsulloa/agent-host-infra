#!/usr/bin/env bats
# Control app: API behaviour (stubbed SDK), static invariants and Terraform
# guard rails. Hermetic: no AWS, no network.

bats_require_minimum_version 1.5.0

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

@test "login trims the pasted token in the PWA and versions stay in sync" {
	f=lambda/control/static/app.js
	grep -qE 'const token = input\.value\.trim\(\);' "$f"
	run grep -nE 'trim\(' lambda/control/auth.py lambda/control/app.py
	[ "$status" -eq 1 ]
	version=$(sed -n 's/^APP_VERSION = "\(.*\)"/\1/p' lambda/control/app.py)
	grep -q "const VERSION = \"${version}\";" "$f"
}

@test "control module has no arbitrary command, destructive or CORS surface" {
	run grep -rniE 'AWS-RunShellScript|TerminateInstances|DeleteTags|delete_tags' modules/control_app --include='*.tf' --exclude-dir=.terraform
	[ "$status" -eq 1 ]
	run grep -rniE 'cors|ingress' modules/control_app --include='*.tf' --exclude-dir=.terraform
	[ "$status" -eq 1 ]
}

@test "control IAM restricts tags, documents and ids" {
	f=modules/control_app/iam.tf
	grep -q 'aws:TagKeys' "$f"
	grep -q 'aws:RequestTag/IdleShutdown' "$f"
	grep -q 'ssm:SendCommand' "$f"
	grep -q 'aws_ssm_document.remote_status.arn' "$f"
	grep -q 'aws_ssm_document.remote_hold.arn' "$f"
	grep -q 'aws_ssm_document.remote_stop.arn' "$f"
}

@test "control Lambda is throttled, public only through the cookie and protected from destroy" {
	f=modules/control_app/main.tf
	grep -q 'reserved_concurrent_executions' "$f"
	grep -qE 'authorization_type *= *"NONE"' "$f"
	grep -q 'AllowFunctionUrl' "$f"
	grep -q 'AllowInvokeViaFunctionUrl' "$f"
	grep -qE 'invoked_via_function_url *= *true' "$f"
	[ "$(grep -cE 'prevent_destroy *= *true' "$f")" -ge 2 ]
}

@test "control secrets stay out of Terraform and documents are private" {
	f=modules/control_app/ssm.tf
	run ! grep -qE '^resource "aws_ssm_parameter"' "$f"
	grep -qE 'from *= *aws_ssm_parameter.token$' "$f"
	grep -qE 'from *= *aws_ssm_parameter.session_key$' "$f"
	grep -q 'allowedPattern' "$f"
	run grep -n 'permissions' "$f"
	[ "$status" -eq 1 ]
}

@test "host role denies reading the control app secrets" {
	grep -q 'DenyControlAppSecrets' modules/host/iam.tf
	grep -q 'parameter/agent-host/control' modules/host/iam.tf
}

@test "host role also denies kms:Decrypt by PARAMETER_ARN and parent-path listing" {
	f=modules/host/iam.tf
	grep -q 'DenyDecryptControlAppSecrets' "$f"
	grep -q 'kms:EncryptionContext:PARAMETER_ARN' "$f"
	grep -q 'DenyControlAppParentPathReads' "$f"
	block=$(awk '/DenyDecryptControlAppSecrets/,/^  }$/' "$f")
	[[ "$block" == *'effect    = "Deny"'* ]]
	[[ "$block" == *'"kms:Decrypt"'* ]]
	[[ "$block" == *'parameter/agent-host/control/*'* ]]
	parent=$(awk '/DenyControlAppParentPathReads/,/^  }$/' "$f")
	[[ "$parent" == *'parameter/agent-host"'* ]]
	[[ "$parent" == *'parameter/agent-host/"'* ]]
	[[ "$parent" == *'ssm:GetParametersByPath'* ]]
}

@test "control log group uses the CMK covered by the bootstrap key policy" {
	block=$(awk '/resource "aws_cloudwatch_log_group" "control"/,/^}/' modules/control_app/main.tf)
	echo "$block" | grep -qE 'kms_key_id *= *var\.kms_key_arn'
	echo "$block" | grep -qE 'name *= *"/aws/lambda/\$\{var\.name\}-control"'
	grep -qF 'log-group:/aws/lambda/${var.name}-*' bootstrap/main.tf
	grep -qE '^name *= *"agent-host"' envs/prod/terraform.tfvars
	boot=$(awk '/variable "name"/,/^}/' bootstrap/variables.tf)
	echo "$boot" | grep -qE 'default *= *"agent-host"'
}

@test "no CloudWatch log group uses the AWS-managed logs alias" {
	run grep -rn 'alias/aws/logs' modules envs --include='*.tf' --exclude-dir=.terraform
	[ "$status" -eq 1 ]
	total=0
	covered=0
	for f in modules/*/*.tf; do
		counts=$(awk '
			/^resource "aws_cloudwatch_log_group"/ { inblock = 1; total++; next }
			inblock && /^}/ { inblock = 0 }
			inblock && /kms_key_id *= *var\.(volume_parking\.)?kms_key_arn/ { covered++ }
			END { print total + 0, covered + 0 }' "$f")
		total=$((total + ${counts% *}))
		covered=$((covered + ${counts#* }))
	done
	[ "$total" -ge 4 ]
	[ "$total" -eq "$covered" ]
}

@test "control app is opt-in by default and enabled in prod" {
	run awk '/variable "enable_control_app"/,/^}/' envs/prod/variables.tf
	[[ "$output" == *"default     = false"* ]]
	grep -qE '^enable_control_app *= *true' envs/prod/terraform.tfvars
	run grep -qE '^control_app_paused *= *true' envs/prod/terraform.tfvars
	[ "$status" -eq 1 ]
}

@test "activation docs never print or inline secrets" {
	f=docs/control-app.md
	run grep -nE -- '--value "\$\(openssl' "$f"
	[ "$status" -eq 1 ]
	run grep -nF 'file:///dev/stdin' "$f"
	[ "$status" -eq 1 ]
	run grep -nE -- '--value' "$f"
	[ "$status" -eq 1 ]
	grep -qF 'umask 077' "$f"
	grep -qF 'tmp=$(mktemp)' "$f"
	grep -qF '"file://$tmp"' "$f"
	run grep -nF 'rm -P --' "$f"
	[ "$status" -eq 1 ]
	grep -qF 'rm -f -- "$tmp"' "$f"
	grep -qF '>|"$tmp"' "$f"
	grep -qF 'The printed condition also contains the account ID' "$f"
	grep -qF 'AWS_PAGER=""' "$f"
	grep -qF "Parameter.Value == 'REPLACE_ME'" "$f"
	grep -qF 'length(Parameter.Value)' "$f"
	grep -qF -- '--placeholder' "$f"
	grep -qF 'rm -f envs/prod/prod.tfplan' "$f"
	grep -q 'DenyControlAppSecrets' "$f"
	grep -q 'Plan: 12 to add, 0 to change, 0 to destroy' "$f"
}

@test "PWA sends the pin and hold values the user chose and polling never overrides the switch" {
	if ! command -v node >/dev/null 2>&1; then
		skip "node not installed (make check-strict requires it)"
	fi
	run node tests/static/control_app_dom_test.mjs
	echo "$output"
	[ "$status" -eq 0 ]
}

@test "PWA listeners read the DOM before act()" {
	f=lambda/control/static/app.js
	run grep -nE 'act\([^;]*event\.' "$f"
	[ "$status" -eq 1 ]
	run grep -nE 'act\(\(\) => [a-zA-Z]+\([^)]*(\.checked|\.value|dataset)' "$f"
	[ "$status" -eq 1 ]
	grep -qF 'const want = event.target.checked;' "$f"
	grep -qE 'if \(!app\.busy\) \{' "$f"
	grep -qF 'pinToggle.disabled = app.busy;' "$f"
}

@test "documented secret helper works in bash and zsh without argv, pager, clobbering or leftovers" {
	command -v openssl >/dev/null 2>&1 || skip "openssl not installed"
	command -v python3 >/dev/null 2>&1 || skip "python3 not installed"
	helper="$BATS_TEST_TMPDIR/helper.sh"
	awk '/^ *put_control_secret\(\) \($/,/^ *\)$/' docs/control-app.md >"$helper"
	[ -s "$helper" ]
	grep -q 'put-parameter' "$helper"

	mkdir -p "$BATS_TEST_TMPDIR/bin"
	cp tests/fixtures/secrets/aws "$BATS_TEST_TMPDIR/bin/aws"
	export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
	export FAKE_AWS_LOG="$BATS_TEST_TMPDIR/aws.log"
	export FAKE_AWS_PATHS="$BATS_TEST_TMPDIR/aws.paths"
	export FAKE_AWS_NAMES='/agent-host/control/(token|session_key)'
	export FAKE_AWS_VALUES='[0-9a-f]{64}|REPLACE_ME'

	no_leftovers() {
		[ -s "$FAKE_AWS_PATHS" ] || return 1
		local p
		while IFS= read -r p; do
			[ ! -e "$p" ] || return 1
		done <"$FAKE_AWS_PATHS"
	}

	shells=(bash)
	if command -v zsh >/dev/null 2>&1; then shells+=(zsh); fi
	for sh in "${shells[@]}"; do
		: >"$FAKE_AWS_LOG"
		: >"$FAKE_AWS_PATHS"

		run "$sh" -c 'source "$1"; put_control_secret /agent-host/control/token && put_control_secret /agent-host/control/session_key' _ "$helper"
		[ "$status" -eq 0 ]
		[ "$output" = $'2\n2' ]
		grep -qxF 'ok /agent-host/control/token 64' "$FAKE_AWS_LOG"
		grep -qxF 'ok /agent-host/control/session_key 64' "$FAKE_AWS_LOG"
		no_leftovers

		: >"$FAKE_AWS_LOG"
		: >"$FAKE_AWS_PATHS"
		run "$sh" -c 'source "$1"; put_control_secret /agent-host/control/token --placeholder' _ "$helper"
		[ "$status" -eq 0 ]
		grep -qxF 'ok /agent-host/control/token 10' "$FAKE_AWS_LOG"
		no_leftovers

		: >"$FAKE_AWS_LOG"
		: >"$FAKE_AWS_PATHS"
		run "$sh" -c 'set -o noclobber; source "$1"; put_control_secret /agent-host/control/token' _ "$helper"
		[ "$status" -eq 0 ]
		[ "$output" = 2 ]
		grep -qxF 'ok /agent-host/control/token 64' "$FAKE_AWS_LOG"
		no_leftovers

		: >"$FAKE_AWS_LOG"
		: >"$FAKE_AWS_PATHS"
		run "$sh" -c 'source "$1"; put_control_secret /agent-host/common/gh_token' _ "$helper"
		[ "$status" -eq 2 ]
		[ ! -s "$FAKE_AWS_LOG" ]
		[ ! -s "$FAKE_AWS_PATHS" ]

		: >"$FAKE_AWS_PATHS"
		FAKE_AWS_RC=255 run "$sh" -c 'source "$1"; put_control_secret /agent-host/control/token' _ "$helper"
		[ "$status" -ne 0 ]
		no_leftovers
	done
}

@test "status screen renders the issue's detail fields with textContent only" {
	for id in instance-id hourly ebs-monthly idle-seconds idle-limit idle-remaining max-uptime-remaining idle-reason idle-updated; do
		grep -q "id=\"$id\"" lambda/control/static/index.html
		grep -q "\"$id\"" lambda/control/static/app.js
	done
	run grep -nE 'innerHTML|outerHTML|insertAdjacentHTML|document\.write' lambda/control/static/app.js
	[ "$status" -eq 1 ]
}

@test "control app start permissions only exist without volume parking" {
	grep -qF 'actions   = var.volume_parking_enabled ? ["ec2:StopInstances"] : ["ec2:StartInstances", "ec2:StopInstances"]' modules/control_app/iam.tf
	[ "$(grep -c 'ec2:StartInstances' modules/control_app/iam.tf)" -eq 1 ]
	local block
	block=$(awk '/dynamic "statement" \{/ { f = 1 } f { print } f && /^  \}$/ { exit }' modules/control_app/iam.tf)
	grep -qF 'for_each = var.volume_parking_enabled ? [] : [1]' <<<"$block"
	grep -qF 'kms:CreateGrant' <<<"$block"
	[ "$(grep -c 'kms:CreateGrant' modules/control_app/iam.tf)" -eq 1 ]
}

@test "control app parking policy is scoped to the state machine" {
	local block
	block=$(awk 'index($0, "resource \"aws_iam_role_policy\" \"parking\" {") == 1 { f = 1 } f { print } f && /^}/ { exit }' modules/control_app/iam.tf)
	grep -qF 'count = var.volume_parking_enabled ? 1 : 0' <<<"$block"
	grep -qF '"states:ListExecutions", "states:StartExecution"' <<<"$block"
	grep -qF 'Resource = var.parking_state_machine_arn' <<<"$block"
	run ! grep -E 'states:\*|"\*"|DescribeExecution|StopExecution|ec2:' <<<"$block"
}
