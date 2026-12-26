#!/usr/bin/env bats
# Volume parking 1/6 (#59) and activation (#64): the instance tolerates missing
# root/data volumes, enable_volume_parking (default false in the module and the
# variables, true in prod tfvars since #64) gates the managed data volume
# (data_live) while data_v2 is forgotten with removed blocks, DLM is disabled by the flag (#63) and the cycle sizes and the
# contract output are published for #60-#64.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

# Prints the top-level block whose first line starts with $2.
tf_block() {
	awk -v hdr="$2" 'index($0, hdr) == 1 { f = 1 } f { print } f && /^}/ { exit }' "$1"
}

has() { grep -Eq "$1" <<<"$2"; }

# Prints the top-level removed block whose `from` is exactly $2.
removed_block() {
	awk -v from="$2" '
		/^removed[ \t]*\{/ { f = 1; b = "" }
		f { b = b $0 "\n" }
		f && /^}/ {
			f = 0
			if (b ~ ("\n[ \t]*from[ \t]*=[ \t]*" from "[ \t]*\n")) { printf "%s", b; exit }
		}
	' "$1"
}

# Copies $1 to $BATS_TEST_TMPDIR/<basename> without the removed block whose
# `from` is $2.
drop_removed() {
	local out="$BATS_TEST_TMPDIR/$(basename "$1")"
	awk -v from="$2" '
		/^removed[ \t]*\{/ && !skip { held = 1; b = "" }
		held { b = b $0 "\n"; if ($0 ~ /^}/) { held = 0; if (b !~ ("\n[ \t]*from[ \t]*=[ \t]*" from "[ \t]*\n")) printf "%s", b }; next }
		{ print }
	' "$1" >"$out"
	if cmp -s "$1" "$out"; then
		printf 'removed block not dropped: %s\n' "$2" >&2
		return 1
	fi
}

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

# Succeeds when compute file $1 ignores the volume-dependent attributes while
# keeping the launch-time root definition and prevent_destroy.
instance_ok() {
	local b ic
	b=$(tf_block "$1" 'resource "aws_instance" "host" {')
	ic=$(grep -E '^[[:space:]]*ignore_changes[[:space:]]*=' <<<"$b") || return 1
	for a in ami user_data 'tags\["IdleShutdown"\]' associate_public_ip_address root_block_device ebs_block_device; do
		has "[[, ]${a}[],]" "$ic" || return 1
	done
	has '^[[:space:]]*prevent_destroy[[:space:]]*=[[:space:]]*true' "$b" || return 1
	has '^[[:space:]]*ebs_optimized[[:space:]]*=[[:space:]]*true' "$b" || return 1
	has '^[[:space:]]*volume_size[[:space:]]*=[[:space:]]*var\.root_volume_gb[[:space:]]*$' "$b" || return 1
	has '^[[:space:]]*encrypted[[:space:]]*=[[:space:]]*true[[:space:]]*$' "$b" || return 1
	has '^[[:space:]]*kms_key_id[[:space:]]*=[[:space:]]*var\.kms_key_arn[[:space:]]*$' "$b" || return 1
	has '^[[:space:]]*delete_on_termination[[:space:]]*=[[:space:]]*true[[:space:]]*$' "$b" || return 1
	# ignore_changes = all would hide every drift.
	! has 'ignore_changes[[:space:]]*=[[:space:]]*all' "$b" || return 1
	# The hidden root size edit still surfaces as a plan warning.
	tf_block "$1" 'check "root_volume_size_applied" {' | grep -q 'aws_instance.host.root_block_device\[0\].volume_size == var.root_volume_gb'
}

# Succeeds when storage file $1 gates data_live on the flag, forgets data_v2
# with removed blocks (destroy = false) and keeps DLM disabled by the flag.
storage_ok() {
	local v a d r
	v=$(tf_block "$1" 'resource "aws_ebs_volume" "data_live" {')
	a=$(tf_block "$1" 'resource "aws_volume_attachment" "data_live" {')
	for r in "$v" "$a"; do
		has '^[[:space:]]*count[[:space:]]*=[[:space:]]*var\.enable_volume_parking[[:space:]]*\?[[:space:]]*0[[:space:]]*:[[:space:]]*1[[:space:]]*$' "$r" || return 1
		has '^[[:space:]]*prevent_destroy[[:space:]]*=[[:space:]]*true' "$r" || return 1
	done
	has '^[[:space:]]*volume_id[[:space:]]*=[[:space:]]*aws_ebs_volume\.data_live\[0\]\.id[[:space:]]*$' "$a" || return 1
	# data_v2 is forgotten, never declared, never moved (#64).
	for r in aws_ebs_volume.data_v2 aws_volume_attachment.data_v2; do
		d=$(removed_block "$1" "$r")
		[[ -n "$d" ]] || return 1
		has '^[[:space:]]*destroy[[:space:]]*=[[:space:]]*false[[:space:]]*$' "$d" || return 1
	done
	if grep -Eq '^resource "aws_(ebs_volume|volume_attachment)" "data_v2"' "$1"; then return 1; fi
	awk '/^moved[ \t]*\{/ { f = 1 } f && /data_v2/ { bad = 1 } f && /^}/ { f = 0 } END { exit bad }' "$1" || return 1
	# DLM is disabled while volume parking runs (#63), never removed.
	d=$(tf_block "$1" 'resource "aws_dlm_lifecycle_policy" "daily" {')
	[[ -n "$d" ]] || return 1
	has '^[[:space:]]*state[[:space:]]*=[[:space:]]*var\.enable_volume_parking[[:space:]]*\?[[:space:]]*"DISABLED"[[:space:]]*:[[:space:]]*"ENABLED"[[:space:]]*$' "$d" || return 1
	! has '^  (count|for_each)[[:space:]]*=' "$d"
}

# Succeeds when variables file $1 declares enable_volume_parking as a bool
# defaulting to false.
flag_ok() {
	local b
	b=$(tf_block "$1" 'variable "enable_volume_parking" {')
	has '^[[:space:]]*type[[:space:]]*=[[:space:]]*bool[[:space:]]*$' "$b" || return 1
	has '^[[:space:]]*default[[:space:]]*=[[:space:]]*false[[:space:]]*$' "$b"
}

@test "the instance ignores volume-dependent attributes and keeps its launch root" {
	run instance_ok modules/host/compute.tf
	[ "$status" -eq 0 ]
	local f=modules/host/compute.tf
	mutate $f ', root_block_device' ''
	run ! instance_ok "$BATS_TEST_TMPDIR/compute.tf"
	mutate $f ', ebs_block_device' ''
	run ! instance_ok "$BATS_TEST_TMPDIR/compute.tf"
	mutate $f ', associate_public_ip_address' ''
	run ! instance_ok "$BATS_TEST_TMPDIR/compute.tf"
	mutate $f 'prevent_destroy = true' 'prevent_destroy = false'
	run ! instance_ok "$BATS_TEST_TMPDIR/compute.tf"
	mutate $f 'kms_key_id            = var.kms_key_arn' 'kms_key_id            = null'
	run ! instance_ok "$BATS_TEST_TMPDIR/compute.tf"
	mutate $f 'ignore_changes = [ami' 'ignore_changes = all #[ami'
	run ! instance_ok "$BATS_TEST_TMPDIR/compute.tf"
	mutate $f 'check "root_volume_size_applied"' 'check "other"'
	run ! instance_ok "$BATS_TEST_TMPDIR/compute.tf"
}

@test "the flag gates data_live, prod forgets data_v2 and DLM is disabled" {
	run storage_ok modules/host/storage.tf
	[ "$status" -eq 0 ]
	local f=modules/host/storage.tf
	mutate $f 'count = var.enable_volume_parking ? 0 : 1' 'count = 1'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f 'prevent_destroy = true' 'prevent_destroy = false' 'resource "aws_volume_attachment" "data_live" {'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	drop_removed $f aws_ebs_volume.data_v2
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	drop_removed $f aws_volume_attachment.data_v2
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f 'destroy = false' 'destroy = true' '  from = aws_ebs_volume.data_v2'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	printf 'moved {\n  from = aws_ebs_volume.data_v2\n  to   = aws_ebs_volume.data_live[0]\n}\n' | cat $f - >"$BATS_TEST_TMPDIR/storage.tf"
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	printf 'resource "aws_ebs_volume" "data_v2" {}\n' | cat $f - >"$BATS_TEST_TMPDIR/storage.tf"
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f 'state = var.enable_volume_parking ? "DISABLED" : "ENABLED"' 'state = "ENABLED"'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f 'state = var.enable_volume_parking ? "DISABLED" : "ENABLED"' 'state = "DISABLED"'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f 'execution_role_arn = aws_iam_role.dlm.arn' 'count = 1' 'resource "aws_dlm_lifecycle_policy" "daily" {'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
}

@test "enable_volume_parking defaults to false in the module and prod; prod tfvars activates it" {
	run flag_ok modules/host/variables.tf
	[ "$status" -eq 0 ]
	run flag_ok envs/prod/variables.tf
	[ "$status" -eq 0 ]
	grep -Eq '^enable_volume_parking[[:space:]]*=[[:space:]]*true[[:space:]]*$' envs/prod/terraform.tfvars
	grep -Eq '^data_volume_gb[[:space:]]*=[[:space:]]*100[[:space:]]*$' envs/prod/terraform.tfvars
	grep -Eq '^[[:space:]]*enable_volume_parking[[:space:]]*=[[:space:]]*var\.enable_volume_parking[[:space:]]*$' envs/prod/main.tf
	mutate modules/host/variables.tf 'default     = false' 'default     = true' 'variable "enable_volume_parking" {'
	run ! flag_ok "$BATS_TEST_TMPDIR/variables.tf"
	mutate envs/prod/terraform.tfvars 'enable_volume_parking      = true' 'enable_volume_parking      = false'
	run ! grep -Eq '^enable_volume_parking[[:space:]]*=[[:space:]]*true[[:space:]]*$' "$BATS_TEST_TMPDIR/terraform.tfvars"
}

@test "cycle sizes are published in SSM only with the flag on" {
	local b
	b=$(cat modules/host/ssm.tf)
	has 'volume_parking_parameters = var\.enable_volume_parking \? \{' "$b"
	has 'root_volume_gb = tostring\(var\.root_volume_gb\)' "$b"
	has 'volume_parking = "enabled"' "$b"
	has 'for_each = merge\(local\.config_parameters, local\.optional_config_parameters, local\.volume_parking_parameters\)' "$b"
	has 'data_volume_gb      = tostring\(var\.data_volume_gb\)' "$b"
	! grep -q 'root_volume_gb' <<<"$(awk '/^  config_parameters = \{/{f=1} f{print} f&&/^  \}/{exit}' modules/host/ssm.tf)"
}

@test "the module and prod expose the volume parking contract" {
	local m p
	m=$(tf_block modules/host/outputs.tf 'output "volume_parking" {')
	for k in enabled instance_id availability_zone kms_key_arn root_device_name data_device_name root_volume_gb data_volume_gb root_volume_gb_param data_volume_gb_param; do
		has "^[[:space:]]*${k}[[:space:]]*=" "$m"
	done
	has 'value[[:space:]]*=[[:space:]]*one\(aws_ebs_volume\.data_live\[\*\]\.id\)' "$(tf_block modules/host/outputs.tf 'output "data_volume_id" {')"
	p=$(tf_block envs/prod/outputs.tf 'output "volume_parking" {')
	has 'value[[:space:]]*=[[:space:]]*module\.host\.volume_parking' "$p"
	grep -Eq '^[[:space:]]*root_device_name[[:space:]]*=[[:space:]]*"/dev/sda1"[[:space:]]*$' modules/host/storage.tf
	grep -Eq '^[[:space:]]*data_device_name[[:space:]]*=[[:space:]]*"/dev/sdg"[[:space:]]*$' modules/host/storage.tf
}

@test "root_volume_gb is a whole number between 8 and 16384 in the module and prod" {
	local f b
	for f in modules/host/variables.tf envs/prod/variables.tf; do
		b=$(tf_block $f 'variable "root_volume_gb" {')
		has 'default[[:space:]]*=[[:space:]]*30' "$b"
		has 'var\.root_volume_gb >= 8' "$b"
		has 'floor\(var\.root_volume_gb\) == var\.root_volume_gb' "$b"
	done
}
