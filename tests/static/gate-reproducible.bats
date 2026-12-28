#!/usr/bin/env bats
# The local gate must be reproducible: pinned tools with hashes, locked
# providers, deterministic checks and justified policy skips.
bats_require_minimum_version 1.5.0

TOOLS="TERRAFORM TFLINT TRIVY SHELLCHECK SHFMT GITLEAKS UV"
PLATFORMS="LINUX_AMD64 LINUX_ARM64 DARWIN_ARM64"

setup() {
	cd "$BATS_TEST_DIRNAME/../.."
	VERSIONS=host/versions.env
	LOCK=host/gate/checkov-requirements.txt
	INSTALLER=host/core/bin/agent-host-gate-tools
}

pin() { grep -m1 "^GATE_$1=" "$VERSIONS" | cut -d= -f2-; }

@test "every gate tool has an exact version, never latest or empty" {
	for tool in $TOOLS CHECKOV BATS; do
		[[ "$(pin "${tool}_VERSION")" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || {
			echo "bad version for $tool"
			return 1
		}
	done
	[[ "$(pin CHECKOV_PYTHON)" =~ ^[0-9]+\.[0-9]+$ ]]
	run ! grep -E '^GATE_[A-Z_0-9]+=(latest)?$' "$VERSIONS"
}

@test "every binary has a sha256 for linux amd64, linux arm64 and darwin arm64" {
	for tool in $TOOLS; do
		for platform in $PLATFORMS; do
			[[ "$(pin "${tool}_SHA256_${platform}")" =~ ^[a-f0-9]{64}$ ]] || {
				echo "missing ${tool}_SHA256_${platform}"
				return 1
			}
		done
	done
	[[ "$(pin BATS_SHA256)" =~ ^[a-f0-9]{64}$ ]]
}

@test "GATE_TERRAFORM_VERSION equals .terraform-version" {
	[ "$(pin TERRAFORM_VERSION)" = "$(tr -d '[:space:]' <.terraform-version)" ]
}

@test "the checkov lock pins checkov and every requirement by version and hash" {
	grep -q "^checkov==$(pin CHECKOV_VERSION) " "$LOCK"
	run ! grep -E '^[A-Za-z0-9][A-Za-z0-9._-]*[[:space:]]*(>=|<=|~=|!=|>|<)' "$LOCK"
	run ! grep -E '^[A-Za-z0-9][A-Za-z0-9._-]*[[:space:]]*$' "$LOCK"
	requirements=$(grep -cE '^[A-Za-z0-9][A-Za-z0-9._-]*==' "$LOCK")
	[ "$requirements" -gt 20 ]
	# Every requirement is followed by at least one hash line.
	awk '
		/^[A-Za-z0-9][A-Za-z0-9._-]*==/ { if (req && !hashed) bad = 1; req = 1; hashed = 0 }
		/--hash=sha256:[a-f0-9]{64}/ { hashed = 1 }
		END { if (req && !hashed) bad = 1; exit bad }
	' "$LOCK"
}

@test "the installer verifies sha256 before extracting and never pipes into a shell" {
	[ -x "$INSTALLER" ]
	[ "$(head -1 "$INSTALLER")" = '#!/usr/bin/env bash' ]
	grep -q '^set -euo pipefail' "$INSTALLER"
	run ! grep -E 'curl[^|]*\|[[:space:]]*(ba)?sh' "$INSTALLER"
	verify_line=$(grep -n 'actual=$(sha256_of' "$INSTALLER" | head -1 | cut -d: -f1)
	extract_line=$(grep -n '^extract() {' "$INSTALLER" | cut -d: -f1)
	call_line=$(grep -n 'download "\$url" "\$sha" "\$file"' "$INSTALLER" | head -1 | cut -d: -f1)
	[ -n "$verify_line" ] && [ -n "$call_line" ]
	grep -q 'unzip -q -o "\$archive"' "$INSTALLER"
	# download (which verifies) is called before extract in install_binary.
	run awk '/^install_binary\(\) \{/ {f=1} f && /download "\$url"/ {d=NR} f && /extract "\$kind"/ {e=NR} /^}/ {if (f) exit} END {exit !(d && e && d < e)}' "$INSTALLER"
	[ "$status" -eq 0 ]
}

@test "checkov is installed from the lock with hashes, no deps and wheels only" {
	grep -q -- '--require-hashes' "$INSTALLER"
	grep -q -- '--no-deps' "$INSTALLER"
	grep -q -- '--only-binary :all:' "$INSTALLER"
	run ! grep -E 'uv tool install|pip install --user|break-system-packages' "$INSTALLER"
}

@test "provision installs make and ripgrep, then the gate tools after the runtime restart, never fatal" {
	grep -qE 'unattended-upgrades make ripgrep' host/core/provision
	grep -q '/opt/agent-host-gate' host/core/provision
	run ! grep -q 'prefix /opt/agent-host/' host/core/provision
	restart=$(grep -n '^run systemctl restart agent-host-runtime.service' host/core/provision | cut -d: -f1)
	call=$(grep -n '^install_gate_tools$' host/core/provision | cut -d: -f1)
	pipeline=$(grep -n '^refresh_agents_pipeline$' host/core/provision | cut -d: -f1)
	[ "$restart" -lt "$call" ] && [ "$call" -lt "$pipeline" ]
	fn=$(sed -n '/^install_gate_tools() {$/,/^}$/p' host/core/provision)
	[[ "$fn" == *'|| rc=$?'* ]]
	[[ "$fn" == *'timeout 1200'* ]]
	[[ "$fn" == *'log warn'* ]]
}

@test "module lock files are ignored and none is versioned" {
	grep -qxF 'modules/*/.terraform.lock.hcl' .gitignore
	[ -z "$(git ls-files 'modules/*/.terraform.lock.hcl')" ]
}

@test "root lock files carry hashes for the three supported platforms" {
	for lock in bootstrap/.terraform.lock.hcl envs/prod/.terraform.lock.hcl; do
		git ls-files --error-unmatch "$lock"
		providers=$(grep -c '^provider "' "$lock")
		[ "$providers" -gt 0 ]
		# Each provider block lists the zh: hashes plus at least three h1: entries.
		awk '
			/^provider "/ { if (n) { if (h < 3) bad = 1 } n = 1; h = 0 }
			/^[[:space:]]+"h1:/ { h++ }
			END { if (n && h < 3) bad = 1; exit bad }
		' "$lock"
	done
}

@test "the gate runs preflight, tree fingerprint and deterministic, unsoftened checks" {
	grep -q 'scripts/gate-preflight.sh' scripts/check.sh
	grep -q 'scripts/gate-tree-state.sh' scripts/check.sh
	grep -q -- '-lockfile=readonly' scripts/check.sh
	grep -q -- '--skip-check-update' scripts/check.sh
	grep -q -- '--skip-download' scripts/check.sh
	run ! grep -E 'checkov[^#]*(--soft-fail|--skip-check )' scripts/check.sh
	run ! grep -E 'trivy[^#]*(--exit-code 0|--ignore-unfixed)' scripts/check.sh
	run ! test -e .checkov.yaml
	run ! test -e .checkov.yml
	grep -q 'available rg' scripts/check.sh
	grep -q 'available jq' scripts/check.sh
}

@test "every policy skip is inline with a justification" {
	run ! grep -rnE '#checkov:skip=[A-Za-z0-9_]+:?[[:space:]]*$' --include='*.tf' --exclude-dir=.terraform .
	run ! grep -rnE '#checkov:skip=[A-Za-z0-9_]+:.{0,9}$' --include='*.tf' --exclude-dir=.terraform .
	has() { grep -A6 "^resource \"$2\" \"$3\" {" "$1" | grep -q "#checkov:skip=$4:"; }
	has bootstrap/main.tf aws_s3_bucket state CKV_AWS_18
	has bootstrap/main.tf aws_s3_bucket state CKV_AWS_144
	has bootstrap/main.tf aws_s3_bucket state CKV2_AWS_62
	has bootstrap/main.tf aws_s3_bucket artifacts CKV_AWS_18
	has bootstrap/main.tf aws_s3_bucket artifacts CKV_AWS_144
	has bootstrap/main.tf aws_s3_bucket artifacts CKV2_AWS_62
	has modules/network/main.tf aws_vpc this CKV2_AWS_11
	has modules/network/main.tf aws_security_group host CKV2_AWS_5
	has modules/host/ssm.tf aws_ssm_parameter config CKV2_AWS_34
	has modules/host/bundle.tf aws_ssm_parameter bundle_key CKV2_AWS_34
	has envs/prod/main.tf aws_ssm_parameter parking_state_machine_arn CKV2_AWS_34
}

@test "the default security group of the VPC is adopted without any rule" {
	block=$(awk '/^resource "aws_default_security_group" "this" \{/ {f=1} f {print} f && /^}/ {exit}' modules/network/main.tf)
	[[ "$block" == *'vpc_id = aws_vpc.this.id'* ]]
	run ! grep -E '^[[:space:]]*(egress|ingress)\b' <<<"$block"
	# Every VPC in the repository is paired with such a block.
	for file in $(grep -rl '^resource "aws_vpc"' --include='*.tf' --exclude-dir=.terraform .); do
		dir=$(dirname "$file")
		grep -q '^resource "aws_default_security_group"' "$dir"/*.tf
	done
}

@test "no test reads file modes with BSD stat first" {
	run ! grep -rnE 'stat -f[^|]*\|\|[^|]*stat -c' tests host bin scripts --include='*.bats' --include='*.sh' --include='*.py' --include='*.mjs' --exclude-dir=.terraform
}

@test "capability checks do not pipe into grep -q under pipefail" {
	run ! grep -nE '\|[[:space:]]*grep -[a-zA-Z]*q' host/core/provision host/core/bin/* host/core/lib/*.sh bin/agent-host
}

@test "the development guide documents the gate tools, rg and jq" {
	grep -q 'make gate-tools' docs/development.md
	grep -q '`rg`' docs/development.md
	grep -q '`jq`' docs/development.md
	grep -q '^gate-tools:' Makefile
}
