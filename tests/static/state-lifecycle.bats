#!/usr/bin/env bats
# State bucket lifecycle (#48): noncurrent state versions expire, expired
# delete markers and incomplete uploads are cleaned, while versioning,
# SSE-KMS and prevent_destroy on the state bucket stay intact.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

# Prints the top-level block that starts with `resource "<type>" "<name>" {`.
tf_block() {
	awk -v hdr="resource \"$2\" \"$3\" {" 'index($0, hdr) == 1 { f = 1 } f { print } f && /^}/ { exit }' "$1"
}

# Copies bootstrap/main.tf to $BATS_TEST_TMPDIR/main.tf replacing the literal
# text $3 with $4 (awk escapes such as \n apply) only inside resource $1.$2.
# Fails if nothing changed so that negative tests are never vacuous.
mutate() {
	awk -v hdr="resource \"$1\" \"$2\" {" -v from="$3" -v to="$4" '
		index($0, hdr) == 1 { f = 1 }
		f && (i = index($0, from)) > 0 { $0 = substr($0, 1, i - 1) to substr($0, i + length(from)) }
		{ print }
		f && /^}/ { f = 0 }
	' bootstrap/main.tf >"$BATS_TEST_TMPDIR/main.tf"
	if cmp -s bootstrap/main.tf "$BATS_TEST_TMPDIR/main.tf"; then
		printf 'mutation not applied: %s\n' "$3" >&2
		return 1
	fi
}

# Succeeds when the state lifecycle in $1 expires only noncurrent versions,
# removes expired delete markers and aborts incomplete multipart uploads.
state_lifecycle_ok() {
	local b rules enabled
	b=$(tf_block "$1" aws_s3_bucket_lifecycle_configuration state)
	[[ -n "$b" ]] || return 1
	grep -Eq '^[[:space:]]*bucket[[:space:]]*=[[:space:]]*aws_s3_bucket\.state\.id[[:space:]]*$' <<<"$b" || return 1
	grep -Eq '^[[:space:]]*noncurrent_days[[:space:]]*=[[:space:]]*var\.state_noncurrent_version_days[[:space:]]*$' <<<"$b" || return 1
	grep -Eq '^[[:space:]]*expired_object_delete_marker[[:space:]]*=[[:space:]]*true[[:space:]]*$' <<<"$b" || return 1
	grep -Eq '^[[:space:]]*days_after_initiation[[:space:]]*=[[:space:]]*[1-9][0-9]*[[:space:]]*$' <<<"$b" || return 1
	rules=$(grep -cE '^[[:space:]]*rule[[:space:]]*\{' <<<"$b")
	enabled=$(grep -cE '^[[:space:]]*status[[:space:]]*=[[:space:]]*"Enabled"[[:space:]]*$' <<<"$b")
	[[ "$rules" -eq 3 && "$enabled" -eq 3 ]] || return 1
	# Never expire or transition the current state object, and never keep
	# extra noncurrent versions beyond the configured age.
	if grep -Eq '^[[:space:]]*(days|date)[[:space:]]*=' <<<"$b"; then return 1; fi
	if grep -Eq '(^|[^_[:alnum:]])(transition|noncurrent_version_transition)[[:space:]]*\{' <<<"$b"; then return 1; fi
	if grep -q 'newer_noncurrent_versions' <<<"$b"; then return 1; fi
	return 0
}

# Succeeds when the state bucket in $1 keeps prevent_destroy, versioning
# Enabled and SSE-KMS with the project CMK.
state_bucket_protected() {
	local b
	b=$(tf_block "$1" aws_s3_bucket state)
	grep -Eq '^[[:space:]]*prevent_destroy[[:space:]]*=[[:space:]]*true[[:space:]]*$' <<<"$b" || return 1
	b=$(tf_block "$1" aws_s3_bucket_versioning state)
	grep -Eq '^[[:space:]]*status[[:space:]]*=[[:space:]]*"Enabled"[[:space:]]*$' <<<"$b" || return 1
	b=$(tf_block "$1" aws_s3_bucket_server_side_encryption_configuration state)
	grep -Eq '^[[:space:]]*sse_algorithm[[:space:]]*=[[:space:]]*"aws:kms"[[:space:]]*$' <<<"$b" || return 1
	grep -Eq '^[[:space:]]*kms_master_key_id[[:space:]]*=[[:space:]]*aws_kms_key\.agent_host\.arn[[:space:]]*$' <<<"$b" || return 1
	return 0
}

@test "state bucket expires noncurrent versions, delete markers and incomplete uploads" {
	state_lifecycle_ok bootstrap/main.tf
}

@test "state bucket keeps prevent_destroy, versioning and SSE-KMS" {
	state_bucket_protected bootstrap/main.tf
}

@test "lifecycle checker rejects unsafe or incomplete rules" {
	mutate aws_s3_bucket_lifecycle_configuration state 'expired_object_delete_marker = true' 'days = 30'
	run ! state_lifecycle_ok "$BATS_TEST_TMPDIR/main.tf"
	mutate aws_s3_bucket_lifecycle_configuration state 'noncurrent_days = var.state_noncurrent_version_days' 'noncurrent_days = 3650'
	run ! state_lifecycle_ok "$BATS_TEST_TMPDIR/main.tf"
	mutate aws_s3_bucket_lifecycle_configuration state 'noncurrent_days = var.state_noncurrent_version_days' 'noncurrent_days = var.state_noncurrent_version_days\n      newer_noncurrent_versions = 5'
	run ! state_lifecycle_ok "$BATS_TEST_TMPDIR/main.tf"
	mutate aws_s3_bucket_lifecycle_configuration state 'noncurrent_version_expiration {' 'noncurrent_version_transition {'
	run ! state_lifecycle_ok "$BATS_TEST_TMPDIR/main.tf"
	mutate aws_s3_bucket_lifecycle_configuration state 'status = "Enabled"' 'status = "Disabled"'
	run ! state_lifecycle_ok "$BATS_TEST_TMPDIR/main.tf"
	mutate aws_s3_bucket_lifecycle_configuration state 'expired_object_delete_marker = true' 'expired_object_delete_marker = false'
	run ! state_lifecycle_ok "$BATS_TEST_TMPDIR/main.tf"
	mutate aws_s3_bucket_lifecycle_configuration state 'bucket = aws_s3_bucket.state.id' 'bucket = aws_s3_bucket.artifacts.id'
	run ! state_lifecycle_ok "$BATS_TEST_TMPDIR/main.tf"
	mutate aws_s3_bucket_lifecycle_configuration state '"aws_s3_bucket_lifecycle_configuration" "state"' '"aws_s3_bucket_lifecycle_configuration" "state_old"'
	run ! state_lifecycle_ok "$BATS_TEST_TMPDIR/main.tf"
}

@test "protection checker rejects a weakened state bucket" {
	mutate aws_s3_bucket state 'prevent_destroy = true' 'prevent_destroy = false'
	run ! state_bucket_protected "$BATS_TEST_TMPDIR/main.tf"
	mutate aws_s3_bucket_versioning state '"Enabled"' '"Suspended"'
	run ! state_bucket_protected "$BATS_TEST_TMPDIR/main.tf"
	mutate aws_s3_bucket_server_side_encryption_configuration state '"aws:kms"' '"AES256"'
	run ! state_bucket_protected "$BATS_TEST_TMPDIR/main.tf"
}

@test "retention variable defaults to 30 days and is bounded" {
	b=$(awk '/^variable "state_noncurrent_version_days" \{/{f=1} f{print} f&&/^}/{exit}' bootstrap/variables.tf)
	grep -Eq '^[[:space:]]*type[[:space:]]*=[[:space:]]*number[[:space:]]*$' <<<"$b"
	grep -Eq '^[[:space:]]*default[[:space:]]*=[[:space:]]*30[[:space:]]*$' <<<"$b"
	grep -qF 'var.state_noncurrent_version_days >= 7' <<<"$b"
	grep -qF 'var.state_noncurrent_version_days <= 90' <<<"$b"
	grep -qF 'floor(var.state_noncurrent_version_days) == var.state_noncurrent_version_days' <<<"$b"
	run ! grep -q 'newer_noncurrent_versions' bootstrap/main.tf
}

@test "docs explain the retention trade-off and link the #18 runbook" {
	grep -qF 'state_noncurrent_version_days' bootstrap/README.md
	grep -qF '../docs/operations.md#migrate-secrets-out-of-the-terraform-state-18-human' bootstrap/README.md
	grep -qF 'state_noncurrent_version_days' docs/operations.md
	grep -qF 'state_noncurrent_version_days' docs/deployment.md
	run ! grep -qF 'tracked in #48' docs/operations.md
}
