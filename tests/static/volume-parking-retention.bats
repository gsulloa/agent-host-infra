#!/usr/bin/env bats
# Volume parking 5/6 (#63): the snapshot retention can delete only verified
# cycle snapshots, only from the reconcile branch, only through its own IAM role
# (tag-scoped, with a Deny for held snapshots), DLM is disabled (not removed)
# while parking runs, and prod exposes the kill switch and retention variables.
# Negatives mutate copies in $BATS_TEST_TMPDIR and always prove the mutation applied.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	export PYTHONDONTWRITEBYTECODE=1
}

# Prints the top-level block whose first line starts with $2.
tf_block() {
	awk -v hdr="$2" 'index($0, hdr) == 1 { f = 1 } f { print } f && /^}/ { exit }' "$1"
}

has() { grep -Eq "$1" <<<"$2"; }

# Copies $1 to $BATS_TEST_TMPDIR/<basename> replacing the first occurrence of
# the literal $2 with $3, only after the first line starting with $4 when given;
# fails if nothing changed so negatives are never vacuous.
mutate() {
	local out="$BATS_TEST_TMPDIR/$(basename "$1")"
	awk -v from="$2" -v to="$3" -v hdr="${4:-}" '
		hdr == "" || index($0, hdr) == 1 { on = 1 }
		on && !done && (i = index($0, from)) > 0 { $0 = substr($0, 1, i - 1) to substr($0, i + length(from)); done = 1 }
		{ print }
	' "$1" >"$out"
	if cmp -s "$1" "$out"; then
		printf 'mutation not applied: %s\n' "$2" >&2
		return 1
	fi
}

# Copies lambda/parking to a fresh directory and prints its path.
lambda_copy() {
	local dir="$BATS_TEST_TMPDIR/lambda-$1"
	rm -rf "$dir"
	mkdir -p "$dir"
	cp lambda/parking/*.py "$dir/"
	printf '%s\n' "$dir"
}

# Rewrites $1 with the python statement(s) in $2 (the file text is in `s`);
# fails when the text did not change.
py_mutate() {
	python3 - "$1" "$2" <<'PY'
import sys
path, code = sys.argv[1], sys.argv[2]
s = open(path).read()
before = s
exec(code)
if s == before:
    sys.exit("mutation not applied")
open(path, "w").write(s)
PY
}

# Prints the lines of the statement of policy file $1 whose Sid is $2.
statement() {
	awk -v sid="\"$2\"" '
		/Sid[[:space:]]*=/ { f = index($0, sid) > 0; next }
		f { print }' "$1"
}

# Succeeds when the retention policy in $1 is scoped by tags, denies held
# snapshots, reads only the lock and state items and grants nothing else.
retention_policy_ok() {
	local b del held
	b=$(tf_block "$1" 'resource "aws_iam_role_policy" "retention" {')
	[[ -n "$b" ]] || return 1
	has '"ec2:DeleteSnapshot"' "$b" || return 1
	for tag in Project ManagedBy AgentHostParking AgentHostInstance AgentHostRole; do
		has "\"ec2:ResourceTag/${tag}\"[[:space:]]*=" "$b" || return 1
	done
	has '"ec2:ResourceTag/AgentHostVerified"[[:space:]]*=[[:space:]]*"false"' "$b" || return 1
	has 'dynamodb:LeadingKeys' "$b" || return 1
	! has 'ec2:DeleteVolume|ec2:CreateTags|ec2:CreateSnapshot' "$b" || return 1
	! has 'Action[[:space:]]*=[[:space:]]*(\[[[:space:]]*)?"\*"' "$b" || return 1
	del=$(statement "$1" DeleteExpiredVerifiedCycleSnapshots)
	has 'Effect[[:space:]]*=[[:space:]]*"Allow"' "$del" || return 1
	has 'Resource[[:space:]]*=[[:space:]]*\[local\.snapshot_arns\]' "$del" || return 1
	! has 'Resource[[:space:]]*=[[:space:]]*(\[[[:space:]]*)?"\*"' "$del" || return 1
	held=$(statement "$1" NeverDeleteHeldSnapshots)
	has 'Effect[[:space:]]*=[[:space:]]*"Deny"' "$held" || return 1
	has 'ec2:ResourceTag/AgentHostRetain' "$held" || return 1
	has '"ec2:DeleteSnapshot"' "$held"
}

@test "retention unit, handler and simulation tests pass" {
	run python3 -m unittest tests.parking.retention_core_test tests.parking.retention_test tests.parking.sim_test.RetentionSimTest
	[ "$status" -eq 0 ]
}

@test "only retention deletes snapshots, after every check" {
	run python3 tests/parking/retention_static_check.py lambda/parking
	[ "$status" -eq 0 ]
	local d
	# 1. another module deletes snapshots
	d=$(lambda_copy other)
	printf '\n\ndef _snap(s):\n    awsio.ec2().delete_snapshot(SnapshotId=s)\n' >>"$d/ops.py"
	run ! python3 tests/parking/retention_static_check.py "$d"
	# 2. the delete moves before the verified check
	d=$(lambda_copy early)
	py_mutate "$d/retention.py" 's = s.replace("        ec2.delete_snapshot(SnapshotId=sid)\n", "        pass\n").replace("    if not rc.is_verified(fresh):\n", "    ec2.delete_snapshot(SnapshotId=sid)\n    if not rc.is_verified(fresh):\n", 1)'
	run ! python3 tests/parking/retention_static_check.py "$d"
	# 3. the second planning disappears
	d=$(lambda_copy oneplan)
	py_mutate "$d/retention.py" 's = s.replace("        second, lock = _plan(cfg, event)\n", "        second, lock = first, lock\n")'
	run ! python3 tests/parking/retention_static_check.py "$d"
	# 4. the lock is no longer renewed before a delete
	d=$(lambda_copy noheartbeat)
	py_mutate "$d/retention.py" 's = s.replace("                _heartbeat(lock, event[\"execution_id\"])\n", "                pass\n")'
	run ! python3 tests/parking/retention_static_check.py "$d"
	# 5. the held check disappears
	d=$(lambda_copy nohold)
	py_mutate "$d/retention.py" 's = s.replace("    if rc.is_held(fresh):\n", "    if False:\n")'
	run ! python3 tests/parking/retention_static_check.py "$d"
	# 6. the pure module learns to call AWS
	d=$(lambda_copy boto)
	printf 'import boto3\n' >>"$d/retention_core.py"
	run ! python3 tests/parking/retention_static_check.py "$d"
	# the volume guard check keeps rejecting deletes outside retention.py
	d=$(lambda_copy guard)
	printf '\n\ndef _snap(s):\n    awsio.ec2().delete_snapshot(SnapshotId=s)\n' >>"$d/ops.py"
	run ! python3 tests/parking/guard_static_check.py "$d"
}

@test "the retention role is tag-scoped and denies held snapshots" {
	run retention_policy_ok modules/parking/iam_retention.tf
	[ "$status" -eq 0 ]
	local f=modules/parking/iam_retention.tf
	mutate $f '          Null = { "ec2:ResourceTag/AgentHostVerified" = "false" }' '          Null = {}'
	run ! retention_policy_ok "$BATS_TEST_TMPDIR/iam_retention.tf"
	mutate $f '"ec2:ResourceTag/AgentHostParking"  = "cycle"' '"ec2:ResourceTag/Other"  = "cycle"'
	run ! retention_policy_ok "$BATS_TEST_TMPDIR/iam_retention.tf"
	mutate $f 'Effect    = "Deny"' 'Effect    = "Allow"'
	run ! retention_policy_ok "$BATS_TEST_TMPDIR/iam_retention.tf"
	mutate $f 'Resource = [local.snapshot_arns]' 'Resource = "*"' '        Sid      = "DeleteExpired'
	run ! retention_policy_ok "$BATS_TEST_TMPDIR/iam_retention.tf"
	mutate $f 'Action   = ["ec2:DescribeSnapshots", "ec2:DescribeVolumes"]' 'Action   = ["ec2:DescribeSnapshots", "ec2:DescribeVolumes", "ec2:DeleteVolume"]'
	run ! retention_policy_ok "$BATS_TEST_TMPDIR/iam_retention.tf"
}

@test "the fake IAM mirrors the retention policy" {
	local fake policy
	fake=$(PYTHONPATH=. python3 -c 'from tests.parking.fakeaws import RETENTION_IAM_TAGS; print("\n".join(sorted(RETENTION_IAM_TAGS)))')
	policy=$(grep -o 'ec2:ResourceTag/[A-Za-z]*' modules/parking/iam_retention.tf | sed 's#ec2:ResourceTag/##' | sort -u)
	[ -n "$fake" ]
	[ "$fake" = "$policy" ]
}

@test "retention runs only from the reconcile branch" {
	run python3 tests/parking/asl_lint.py modules/parking/state_machine.asl.json
	[ "$status" -eq 0 ]
	run ! grep -qi 'deletesnapshot' modules/parking/state_machine.asl.json
	local d="$BATS_TEST_TMPDIR/asl"
	mkdir -p "$d"
	cp modules/parking/state_machine.asl.json "$d/park.json"
	py_mutate "$d/park.json" 'i = s.index("\"RetainChoice\""); j = s.index("\"StringEquals\": \"reconcile\"", i); s = s[:j] + "\"StringEquals\": \"park\"" + s[j + len("\"StringEquals\": \"reconcile\""):]'
	run ! python3 tests/parking/asl_lint.py "$d/park.json"
	cp modules/parking/state_machine.asl.json "$d/finish.json"
	py_mutate "$d/finish.json" 'i = s.index("\"ParkGuard\": {"); j = s.index("\"Next\": \"RetainChoice\"", i); s = s[:j] + "\"Next\": \"Finish\"" + s[j + len("\"Next\": \"RetainChoice\""):]'
	run ! python3 tests/parking/asl_lint.py "$d/finish.json"
}

@test "DLM is disabled, not removed, while parking" {
	local d
	grep -Eq '^[[:space:]]*state[[:space:]]*=[[:space:]]*var\.enable_volume_parking \? "DISABLED" : "ENABLED"[[:space:]]*$' modules/host/storage.tf
	grep -q 'resource "aws_iam_role" "dlm" {' modules/host/storage.tf
	grep -q 'resource "aws_iam_role_policy" "dlm" {' modules/host/storage.tf
	d=$(tf_block modules/host/storage.tf 'resource "aws_iam_role_policy" "dlm" {')
	run ! has '^  (count|for_each)[[:space:]]*=' "$d"
	d=$(tf_block modules/host/storage.tf 'resource "aws_dlm_lifecycle_policy" "daily" {')
	run ! has '^  (count|for_each)[[:space:]]*=' "$d"
	mutate modules/host/storage.tf 'state = var.enable_volume_parking ? "DISABLED" : "ENABLED"' 'state = "ENABLED"'
	run ! grep -Eq '^[[:space:]]*state[[:space:]]*=[[:space:]]*var\.enable_volume_parking \? "DISABLED" : "ENABLED"' "$BATS_TEST_TMPDIR/storage.tf"
}

# Succeeds when prod variables file $1 declares the kill switch and the
# retention variables with their defaults and bounds.
prod_vars_ok() {
	local b
	b=$(tf_block "$1" 'variable "volume_parking_triggers_enabled" {')
	has '^[[:space:]]*type[[:space:]]*=[[:space:]]*bool[[:space:]]*$' "$b" || return 1
	has '^[[:space:]]*default[[:space:]]*=[[:space:]]*true[[:space:]]*$' "$b" || return 1
	b=$(tf_block "$1" 'variable "volume_parking_keep_last" {')
	has '^[[:space:]]*default[[:space:]]*=[[:space:]]*3[[:space:]]*$' "$b" || return 1
	has 'var\.volume_parking_keep_last >= 1 &&' "$b" || return 1
	has 'var\.volume_parking_keep_last <= 20' "$b" || return 1
	b=$(tf_block "$1" 'variable "volume_parking_keep_daily_days" {')
	has '^[[:space:]]*default[[:space:]]*=[[:space:]]*7[[:space:]]*$' "$b" || return 1
	has 'var\.volume_parking_keep_daily_days >= 0 &&' "$b" || return 1
	has 'var\.volume_parking_keep_daily_days <= 35' "$b" || return 1
	b=$(tf_block "$1" 'variable "volume_parking_retention_dry_run" {')
	has '^[[:space:]]*default[[:space:]]*=[[:space:]]*false[[:space:]]*$' "$b"
}

@test "prod passes the retention and kill switch variables" {
	local b
	b=$(tf_block envs/prod/main.tf 'module "parking" {')
	has 'triggers_enabled[[:space:]]*=[[:space:]]*var\.volume_parking_triggers_enabled' "$b"
	has 'snapshot_keep_last[[:space:]]*=[[:space:]]*var\.volume_parking_keep_last' "$b"
	has 'snapshot_keep_daily_days[[:space:]]*=[[:space:]]*var\.volume_parking_keep_daily_days' "$b"
	has 'snapshot_retention_dry_run[[:space:]]*=[[:space:]]*var\.volume_parking_retention_dry_run' "$b"
	run prod_vars_ok envs/prod/variables.tf
	[ "$status" -eq 0 ]
	run ! grep -q 'volume_parking_' envs/prod/terraform.tfvars
	local f=envs/prod/variables.tf
	mutate $f 'default     = 3' 'default     = 0' 'variable "volume_parking_keep_last" {'
	run ! prod_vars_ok "$BATS_TEST_TMPDIR/variables.tf"
	mutate $f 'var.volume_parking_keep_last >= 1 &&' 'var.volume_parking_keep_last >= 0 &&'
	run ! prod_vars_ok "$BATS_TEST_TMPDIR/variables.tf"
	mutate $f 'default     = true' 'default     = false' 'variable "volume_parking_triggers_enabled" {'
	run ! prod_vars_ok "$BATS_TEST_TMPDIR/variables.tf"
}

@test "parking docs cover every error code, phase, runbook section and variable" {
	run python3 -I tests/static/parking_docs_check.py .
	[ "$status" -eq 0 ]
	grep -v '`guard_rejected`' docs/operations.md >"$BATS_TEST_TMPDIR/ops.txt"
	! cmp -s docs/operations.md "$BATS_TEST_TMPDIR/ops.txt"
	local fake="$BATS_TEST_TMPDIR/repo"
	mkdir -p "$fake/docs" "$fake/lambda" "$fake/envs"
	cp -R lambda/parking lambda/control "$fake/lambda/"
	cp -R envs/prod "$fake/envs/"
	cp docs/deployment.md "$fake/docs/"
	cp "$BATS_TEST_TMPDIR/ops.txt" "$fake/docs/operations.md"
	run python3 -I tests/static/parking_docs_check.py "$fake"
	[ "$status" -eq 1 ]
	[[ "$output" == *guard_rejected* ]]
	grep -v '^### Kill switch' docs/operations.md >"$fake/docs/operations.md"
	run python3 -I tests/static/parking_docs_check.py "$fake"
	[ "$status" -eq 1 ]
	[[ "$output" == *"Kill switch"* ]]
}

@test "docs never use --value and keep a single ssm put-parameter and the diagrams" {
	[ "$(grep -c 'aws ssm put-parameter' docs/operations.md)" -eq 1 ]
	run ! grep -n -- '--value' README.md docs/operations.md docs/control-app.md docs/deployment.md
	grep -q '^```mermaid' README.md
	[ "$(grep -c 'stateDiagram-v2' README.md)" -ge 2 ]
}
