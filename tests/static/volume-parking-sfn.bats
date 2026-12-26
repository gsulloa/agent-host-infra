#!/usr/bin/env bats
# Volume parking 2/6 (#60): the Step Function that parks and restores the host
# volumes can only delete a volume through the guard Lambda, after every check,
# and the whole module stays behind enable_volume_parking. Negatives mutate
# copies in $BATS_TEST_TMPDIR and always prove the mutation applied.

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

# Succeeds when the guard role grants DeleteVolume behind the project, instance
# and role tags plus the availability zone. $1 = iam_guard.tf, $2 = main.tf.
guard_policy_ok() {
	local b
	b=$(awk 'index($0, "Sid      = \"DeleteVerifiedHostVolumes\"") { f = 1 } f { print } f && /^      },/ { exit }' "$1")
	[[ -n "$b" ]] || return 1
	has 'Action[[:space:]]*=[[:space:]]*\["ec2:DeleteVolume"\]' "$b" || return 1
	has 'local\.resource_tag_match' "$b" || return 1
	has '"ec2:ResourceTag/AgentHostRole"' "$b" || return 1
	has '"ec2:AvailabilityZone"' "$b" || return 1
	local m
	m=$(awk '/^  resource_tag_match = \{/ { f = 1 } f { print } f && /^  \}/ { exit }' "$2")
	has '"ec2:ResourceTag/Project"' "$m" || return 1
	has '"ec2:ResourceTag/AgentHostInstance"' "$m"
}

# Succeeds when ec2:DeleteVolume appears in exactly one Terraform file of
# directory $1, which must be iam_guard.tf.
only_guard_deletes() {
	local files
	files=$(grep -rl --include='*.tf' '"ec2:DeleteVolume"' "$1" || true)
	[[ "$files" == */iam_guard.tf && "$(wc -l <<<"$files")" -eq 1 ]]
}

# Succeeds when the parking module is instantiated once, behind the flag, and
# nothing else references it. $1 = envs/prod/main.tf, $2 = envs/prod/outputs.tf.
parking_gated() {
	local b
	b=$(tf_block "$1" 'module "parking" {')
	has '^[[:space:]]*count[[:space:]]*=[[:space:]]*var\.enable_volume_parking \? 1 : 0[[:space:]]*$' "$b" || return 1
	has 'source[[:space:]]*=[[:space:]]*"\.\./\.\./modules/parking"' "$b" || return 1
	has 'one\(module\.parking\[\*\]\.state_machine_arn\)' "$(cat "$2")" || return 1
	has 'one\(module\.parking\[\*\]\.table_name\)' "$(cat "$2")"
}

@test "python unit, handler and simulation tests pass" {
	run python3 -m unittest discover -s tests/parking -p '*_test.py' -t .
	[ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "the state machine never calls DeleteVolume" {
	run ! grep -qi 'deletevolume' modules/parking/state_machine.asl.json
	run python3 tests/parking/asl_lint.py modules/parking/state_machine.asl.json
	[ "$status" -eq 0 ]
	sed 's#arn:aws:states:::aws-sdk:ec2:startInstances#arn:aws:states:::aws-sdk:ec2:deleteVolume#' \
		modules/parking/state_machine.asl.json >"$BATS_TEST_TMPDIR/bad.asl.json"
	! cmp -s modules/parking/state_machine.asl.json "$BATS_TEST_TMPDIR/bad.asl.json"
	run ! python3 tests/parking/asl_lint.py "$BATS_TEST_TMPDIR/bad.asl.json"
}

@test "only the guard Lambda deletes volumes, after every check" {
	run python3 tests/parking/guard_static_check.py lambda/parking
	[ "$status" -eq 0 ]
	local d
	# 1. another module deletes a volume
	d=$(lambda_copy ops)
	printf '\n\ndef _stray(v):\n    awsio.ec2().delete_volume(VolumeId=v)\n' >>"$d/ops.py"
	run ! python3 tests/parking/guard_static_check.py "$d"
	# 2. the delete moves before the first evaluate_guard
	d=$(lambda_copy early)
	py_mutate "$d/guard.py" 's = s.replace("        ec2.delete_volume(VolumeId=volume_id)\n", "        pass\n").replace("    ddb = awsio.table()\n", "    ddb = awsio.table()\n    ec2.delete_volume(VolumeId=\"x\")\n", 1)'
	run ! python3 tests/parking/guard_static_check.py "$d"
	# 3. a failed evaluation no longer raises
	d=$(lambda_copy noraise)
	py_mutate "$d/guard.py" 's = s.replace("        raise GuardRejected(*failures)\n", "        pass\n", 1)'
	run ! python3 tests/parking/guard_static_check.py "$d"
	# 4. the second evaluation disappears
	d=$(lambda_copy noreread)
	py_mutate "$d/guard.py" 'i = s.rfind("failures = core.evaluate_guard"); j = s.index("    if failures:", i); s = s[:i] + "failures = []\n" + s[j:]'
	run ! python3 tests/parking/guard_static_check.py "$d"
	# 5. the conditional lock update disappears
	d=$(lambda_copy nolock)
	py_mutate "$d/guard.py" 's = s.replace("ConditionExpression=core.COND_LOCK_DELETE", "ConditionExpression=core.COND_LOCK_OWNER")'
	run ! python3 tests/parking/guard_static_check.py "$d"
	# 6. snapshots are never deleted
	d=$(lambda_copy snap)
	printf '\n\ndef _snap(s):\n    awsio.ec2().delete_snapshot(SnapshotId=s)\n' >>"$d/ops.py"
	run ! python3 tests/parking/guard_static_check.py "$d"
}

@test "ec2:DeleteVolume is granted only to the guard role, with tag conditions" {
	run only_guard_deletes modules
	[ "$status" -eq 0 ]
	run ! grep -rq --include='*.tf' --include='*.hcl' '"ec2:DeleteVolume"' envs bootstrap
	run guard_policy_ok modules/parking/iam_guard.tf modules/parking/main.tf
	[ "$status" -eq 0 ]
	mutate modules/parking/main.tf '"ec2:ResourceTag/AgentHostInstance" = local.vp.instance_id' '"ec2:ResourceTag/Other" = local.vp.instance_id' '  resource_tag_match = {'
	run ! guard_policy_ok modules/parking/iam_guard.tf "$BATS_TEST_TMPDIR/main.tf"
	mutate modules/parking/iam_guard.tf 'local.resource_tag_match' '{}' '        Sid      = "DeleteVerifiedHostVolumes"'
	run ! guard_policy_ok "$BATS_TEST_TMPDIR/iam_guard.tf" modules/parking/main.tf
	mutate modules/parking/iam_guard.tf '"ec2:AvailabilityZone"          = local.vp.availability_zone' '"ec2:Other" = local.vp.availability_zone'
	run ! guard_policy_ok "$BATS_TEST_TMPDIR/iam_guard.tf" modules/parking/main.tf
	# a delete grant in another role breaks the single-owner rule
	local dir="$BATS_TEST_TMPDIR/modules"
	mkdir -p "$dir"
	cp -R modules/parking "$dir/parking"
	printf '# "ec2:DeleteVolume"\n' >>"$dir/parking/iam_sfn.tf"
	run ! only_guard_deletes "$dir"
}

@test "only the retention role can delete snapshots" {
	[ "$(grep -rl 'ec2:DeleteSnapshot' modules/parking --include='*.tf' --exclude-dir=.terraform)" = "modules/parking/iam_retention.tf" ]
	run ! grep -rq 'ec2:DeleteSnapshot' lambda/parking --include='*.py'
	run ! grep -rq 'delete_snapshot' lambda/parking --include='*.py' --exclude=retention.py
	# Outside modules/parking only the DLM role of the host module grants it.
	[ "$(grep -rl 'ec2:DeleteSnapshot' modules envs bootstrap --include='*.tf' --exclude-dir=parking --exclude-dir=.terraform)" = "modules/host/storage.tf" ]
}

@test "every parking resource sits behind enable_volume_parking" {
	run parking_gated envs/prod/main.tf envs/prod/outputs.tf
	[ "$status" -eq 0 ]
	[ "$(grep -rlE 'source[[:space:]]*=.*modules/parking' envs modules bootstrap --include='*.tf' | tr '\n' ' ')" = "envs/prod/main.tf " ]
	mutate envs/prod/main.tf 'count  = var.enable_volume_parking ? 1 : 0' 'count  = 1' 'module "parking" {'
	run ! parking_gated "$BATS_TEST_TMPDIR/main.tf" envs/prod/outputs.tf
	mutate envs/prod/outputs.tf 'one(module.parking[*].table_name)' 'module.parking[0].table_name'
	run ! parking_gated envs/prod/main.tf "$BATS_TEST_TMPDIR/outputs.tf"
}

@test "the host instance ignores the DataState tag" {
	local b
	b=$(tf_block modules/host/compute.tf 'resource "aws_instance" "host" {')
	has 'ignore_changes[[:space:]]*=.*tags\["DataState"\]' "$b"
	mutate modules/host/compute.tf ' tags["DataState"],' ''
	b=$(tf_block "$BATS_TEST_TMPDIR/compute.tf" 'resource "aws_instance" "host" {')
	run ! has 'ignore_changes[[:space:]]*=.*tags\["DataState"\]' "$b"
}

@test "Recycle Bin keeps cycle snapshots and is protected from destroy" {
	local b v
	b=$(tf_block modules/parking/storage.tf 'resource "aws_rbin_rule" "cycle_snapshots" {')
	has 'resource_type[[:space:]]*=[[:space:]]*"EBS_SNAPSHOT"' "$b"
	has 'resource_tag_key[[:space:]]*=[[:space:]]*"AgentHostParking"' "$b"
	has 'resource_tag_value[[:space:]]*=[[:space:]]*"cycle"' "$b"
	has 'prevent_destroy[[:space:]]*=[[:space:]]*true' "$b"
	v=$(tf_block modules/parking/variables.tf 'variable "snapshot_recycle_bin_days" {')
	has 'default[[:space:]]*=[[:space:]]*7[[:space:]]*$' "$v"
	# Recycle Bin cannot lock tag-level rules; a lock block would be rejected.
	run ! has 'lock_configuration' "$b"
	b=$(tf_block modules/parking/storage.tf 'resource "aws_dynamodb_table" "parking" {')
	has 'deletion_protection_enabled[[:space:]]*=[[:space:]]*true' "$b"
	has 'prevent_destroy[[:space:]]*=[[:space:]]*true' "$b"
}

@test "restores use the CMK explicitly and only verified snapshots" {
	grep -q '"KmsKeyId"' lambda/parking/ops.py
	grep -q 'AgentHostVerified' modules/parking/iam_ops.tf
	grep -q '"ec2:ParentSnapshot"' modules/parking/iam_ops.tf
	grep -q 'TAG_VERIFIED' lambda/parking/parking_core.py
}

@test "the Lambdas and the state machine handle nothing secret" {
	run ! grep -n 'WithDecryption' lambda/parking/*.py
	run ! grep -n 'SecureString' modules/parking/*.tf
	run ! grep -rn 'aws_ssm_parameter' modules/parking --include='*.tf'
}
