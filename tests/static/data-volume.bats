#!/usr/bin/env bats
# Data volume shrink (#53): the data volume is the smaller encrypted data_live
# (data_v2 until #64) on /dev/sdg, the original volume and attachment and, since
# volume parking was activated (#64), data_v2 are only forgotten with removed
# blocks (destroy = false), the size and budget defaults agree with the
# documented cost and the runbook covers the manual migration.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

# Prints the top-level block whose first line starts with $2.
tf_block() {
	awk -v hdr="$2" 'index($0, hdr) == 1 { f = 1 } f { print } f && /^}/ { exit }' "$1"
}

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

# Copies $1 to $BATS_TEST_TMPDIR/<basename> replacing the first occurrence of
# the literal $2 with $3, only after the first line starting with $4 when given.
# Fails if nothing changed so negatives are never
# vacuous.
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

has() { grep -Eq "$1" <<<"$2"; }

# Succeeds when the storage file $1 declares only the smaller data_live volume
# and attachment and merely forgets the original ones and data_v2.
storage_ok() {
	local v a r
	v=$(tf_block "$1" 'resource "aws_ebs_volume" "data_live" {')
	[[ -n "$v" ]] || return 1
	has '^[[:space:]]*size[[:space:]]*=[[:space:]]*var\.data_volume_gb[[:space:]]*$' "$v" || return 1
	has '^[[:space:]]*type[[:space:]]*=[[:space:]]*"gp3"[[:space:]]*$' "$v" || return 1
	has '^[[:space:]]*encrypted[[:space:]]*=[[:space:]]*true[[:space:]]*$' "$v" || return 1
	has '^[[:space:]]*kms_key_id[[:space:]]*=[[:space:]]*var\.kms_key_arn[[:space:]]*$' "$v" || return 1
	has '^[[:space:]]*availability_zone[[:space:]]*=[[:space:]]*var\.availability_zone[[:space:]]*$' "$v" || return 1
	has '^[[:space:]]*Snapshot[[:space:]]*=[[:space:]]*"daily"[[:space:]]*$' "$v" || return 1
	has '^[[:space:]]*prevent_destroy[[:space:]]*=[[:space:]]*true[[:space:]]*$' "$v" || return 1
	a=$(tf_block "$1" 'resource "aws_volume_attachment" "data_live" {')
	[[ -n "$a" ]] || return 1
	has '^[[:space:]]*device_name[[:space:]]*=[[:space:]]*local\.data_device_name[[:space:]]*$' "$a" || return 1
	grep -Eq '^[[:space:]]*data_device_name[[:space:]]*=[[:space:]]*"/dev/sdg"[[:space:]]*$' "$1" || return 1
	has '^[[:space:]]*volume_id[[:space:]]*=[[:space:]]*aws_ebs_volume\.data_live\[0\]\.id[[:space:]]*$' "$a" || return 1
	has '^[[:space:]]*instance_id[[:space:]]*=[[:space:]]*aws_instance\.host\.id[[:space:]]*$' "$a" || return 1
	if grep -Eq '^resource "aws_ebs_volume" "data" \{' "$1"; then return 1; fi
	if grep -Eq '^resource "aws_volume_attachment" "data" \{' "$1"; then return 1; fi
	for r in aws_ebs_volume.data aws_volume_attachment.data aws_ebs_volume.data_v2 aws_volume_attachment.data_v2; do
		b=$(removed_block "$1" "$r")
		[[ -n "$b" ]] || return 1
		has '^[[:space:]]*destroy[[:space:]]*=[[:space:]]*false[[:space:]]*$' "$b" || return 1
	done
	if grep -Eq '(^|[^_[:alnum:]])destroy[[:space:]]*=[[:space:]]*true' "$1"; then return 1; fi
	return 0
}

# Succeeds when the data_volume_gb variable in $1 defaults to 30 and enforces a
# whole number of at least 20 GiB.
size_var_ok() {
	local b
	b=$(tf_block "$1" 'variable "data_volume_gb" {')
	has '^[[:space:]]*default[[:space:]]*=[[:space:]]*30[[:space:]]*$' "$b" || return 1
	has 'var\.data_volume_gb >= 20' "$b" || return 1
	has 'floor\(var\.data_volume_gb\) == var\.data_volume_gb' "$b" || return 1
}

# Prints monthly_budget_usd from a tfvars file.
budget_of() {
	sed -nE 's/^[[:space:]]*monthly_budget_usd[[:space:]]*=[[:space:]]*([0-9]+(\.[0-9]+)?)[[:space:]]*$/\1/p' "$1"
}

# Prints the baseline of the README cost table.
baseline_of() {
	sed -nE 's/^\| \*\*Baseline\*\* \| \| \*\*~([0-9]+(\.[0-9]+)?)\*\* \|$/\1/p' "$1"
}

# Succeeds when the budget in tfvars $1 exceeds the baseline documented in $2.
budget_ok() {
	local b x
	b=$(budget_of "$1")
	x=$(baseline_of "$2")
	[[ -n "$b" && -n "$x" ]] || return 1
	awk -v b="$b" -v x="$x" 'BEGIN { exit !(b > x) }'
}

# Prints references to the forgotten volumes or attachments (data, data_v2)
# under $1, ignoring the `from` lines of removed blocks.
old_refs() {
	grep -rEn 'aws_(ebs_volume|volume_attachment)\.data(_v2)?([^_A-Za-z0-9]|$)' "$1" --include='*.tf' |
		grep -Ev '^[^:]+:[0-9]+:[[:space:]]*from[[:space:]]*=' || true
}

@test "the smaller data volume is encrypted, protected, snapshotted and on /dev/sdg" {
	run storage_ok modules/host/storage.tf
	[ "$status" -eq 0 ]
}

@test "storage check fails on each unsafe mutation" {
	local f=modules/host/storage.tf
	mutate $f 'destroy = false' 'destroy = true'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f 'prevent_destroy = true' 'prevent_destroy = false'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f '"/dev/sdg"' '"/dev/sdf"'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f 'encrypted         = true' 'encrypted         = false'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f 'Snapshot = "daily"' 'Snapshot = "weekly"'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	mutate $f 'resource "aws_ebs_volume" "data_live"' 'resource "aws_ebs_volume" "data"'
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	drop_removed $f aws_volume_attachment.data_v2
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	drop_removed $f aws_ebs_volume.data_v2
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	drop_removed $f aws_volume_attachment.data
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
	drop_removed $f aws_ebs_volume.data
	run ! storage_ok "$BATS_TEST_TMPDIR/storage.tf"
}

@test "nothing references the forgotten volume or attachment" {
	[ -z "$(old_refs modules)" ]
	[ -z "$(old_refs envs)" ]
	mkdir "$BATS_TEST_TMPDIR/neg"
	printf 'output "x" {\n  value = aws_ebs_volume.data.id\n}\n' >"$BATS_TEST_TMPDIR/neg/x.tf"
	run ! test -z "$(old_refs "$BATS_TEST_TMPDIR/neg")"
	printf 'output "x" {\n  value = aws_ebs_volume.data_v2[0].id\n}\n' >"$BATS_TEST_TMPDIR/neg/x.tf"
	run ! test -z "$(old_refs "$BATS_TEST_TMPDIR/neg")"
}

@test "data_volume_id outputs the new volume" {
	run tf_block modules/host/outputs.tf 'output "data_volume_id" {'
	[ "$status" -eq 0 ]
	[[ "$output" == *"one(aws_ebs_volume.data_live[*].id)"* ]]
}

@test "data_volume_gb defaults to 30 with a 20 GiB minimum in the module and prod" {
	run size_var_ok modules/host/variables.tf
	[ "$status" -eq 0 ]
	run size_var_ok envs/prod/variables.tf
	[ "$status" -eq 0 ]
	for f in modules/host/variables.tf envs/prod/variables.tf; do
		mutate $f 'default     = 30' 'default     = 100' 'variable "data_volume_gb" {'
		run ! size_var_ok "$BATS_TEST_TMPDIR/variables.tf"
		mutate $f '>= 20' '> 0'
		run ! size_var_ok "$BATS_TEST_TMPDIR/variables.tf"
	done
}

@test "the budget is above the documented baseline and defaults agree" {
	local b
	run budget_ok envs/prod/terraform.tfvars README.md
	[ "$status" -eq 0 ]
	b=$(budget_of envs/prod/terraform.tfvars)
	for f in modules/host/variables.tf envs/prod/variables.tf; do
		run tf_block $f 'variable "monthly_budget_usd" {'
		[[ "$output" =~ default[[:space:]]*=[[:space:]]*${b}($|[[:space:]]) ]]
	done
	[[ "$(tr -s '[:space:]' ' ' <docs/operations.md)" == *"default monthly budget is \$$b "* ]]
	mutate envs/prod/terraform.tfvars 'monthly_budget_usd         = '"$b" 'monthly_budget_usd = 5'
	run ! budget_ok "$BATS_TEST_TMPDIR/terraform.tfvars" README.md
}

# Prints the README subsection whose heading starts with "### $1", up to the next heading.
readme_section() {
	awk -v h="### $1" 'index($0, h) == 1 { f = 1; next } f && /^##/ { exit } f' "$2"
}

# Succeeds when the README $1 documents the live and parking storage costs separately.
cost_ok() {
	local live park
	live=$(readme_section 'Live volumes (' "$1")
	park=$(readme_section 'Volume parking (' "$1")
	grep -qF '60 GiB × 0.08' <<<"$live" || return 1
	grep -qF '4.80' <<<"$live" || return 1
	! grep -qF '130 GiB' <<<"$live" || return 1
	! grep -qF '100 GiB data' <<<"$live" || return 1
	grep -qF '130 GiB' <<<"$park" || return 1
	grep -qF '2.70–3.00' <<<"$park" || return 1
	! grep -qF '60 GiB × 0.08' <<<"$park"
}

@test "documented storage cost matches the default sizes" {
	cost_ok README.md
	grep -qF 'about 7.50' docs/deployment.md
	local live_line
	live_line=$(grep -nF '### Live volumes (' README.md | cut -d: -f1)
	awk -v n="$live_line" '{ print } NR == n { print "130 GiB" }' README.md >"$BATS_TEST_TMPDIR/README.md"
	run ! cost_ok "$BATS_TEST_TMPDIR/README.md"
}

# Prints the shrink runbook section of the operations doc $1.
runbook() {
	awk '/^## Shrink the data volume \(#53, human\)$/ { f = 1; next } f && /^## / { exit } f' "$1"
}

# Prints the lines of stdin from the first one starting with $1 up to (excluding)
# the first later one starting with $2.
between() {
	awk -v a="$1" -v b="$2" 'index($0, a) == 1 { f = 1 } f && index($0, b) == 1 && !index($0, a) { exit } f' 
}

# Line number of the first line containing the fixed string $1 in stdin.
line_of() {
	grep -nF -m1 -- "$1" | cut -d: -f1
}

# Succeeds when the runbook in $1 has every required anchor, in order.
runbook_ok() {
	local s b d t n flat
	s=$(runbook "$1")
	[ -n "$s" ]
	flat=$(tr -s '[:space:]' ' ' <<<"$s")
	for t in 'create-snapshot' 'make hold ARGS=3h' 'rsync -aHAX' '--checksum' 'e2label' 'e2label "$OLD_DEV" agent-host-old' 'make provision' '### Rollback' '### Retire the old volume' 'aws ec2 delete-volume' 'sudo -i'; do
		grep -qF -- "$t" <<<"$s" || return 1
	done
	# Step 6 restarts from a cold boot; the new volume is encrypted with the CMK alias.
	[[ "$flat" == *'fresh boot: `make down`, wait until the instance is `stopped`'* ]] || return 1
	[[ "$flat" == *'--kms-key-id alias/agent-host --tag-specifications'* ]] || return 1
	# The runtime is blocked with a temporary drop-in, never with mask.
	grep -Eq 'systemctl (un)?mask' <<<"$s" && return 1
	[ "$(grep -c "printf '\[Unit\]\\\\nRefuseManualStart=yes\\\\n' > /run/systemd/system/agent-host-runtime.service.d/53-migration.conf" <<<"$s")" -ge 2 ] || return 1
	[ "$(grep -c 'rm -f /run/systemd/system/agent-host-runtime.service.d/53-migration.conf' <<<"$s")" -ge 3 ] || return 1
	grep -qF 'systemctl show -p RefuseManualStart agent-host-runtime.service   # must print RefuseManualStart=yes' <<<"$s" || return 1
	# Step 12 removes the drop-in before the label swap ends and before make provision.
	n=$(line_of 'rm -f /run/systemd/system/agent-host-runtime.service.d/53-migration.conf' <<<"$s")
	[ -n "$n" ] && [ "$n" -lt "$(line_of '13. On the workstation run `make provision`' <<<"$s")" ] || return 1
	# Rollback B: copy back to the old volume before relabeling.
	b=$(between '- **B.' '- **C.' <<<"$s")
	[ -n "$b" ]
	[ "$(line_of '/home/agent/ /mnt/agent-host-data-old/' <<<"$b")" -lt "$(line_of 'e2label "$NEW_DEV" agent-host-new' <<<"$b")" ] || return 1
	# Rollback D: project tags so DLM and the budget see the restored volume.
	d=$(between '- **D.' '- Terraform:' <<<"$s")
	for t in 'Key=Project,Value=agent-host}' 'Key=Snapshot,Value=daily}'; do
		grep -qF -- "$t" <<<"$d" || return 1
	done
	grep -qF 'OLD_VOL' <<<"$d" || return 1
	grep -qF 'OLD_DEV' <<<"$(between '- **C.' '- **D.' <<<"$s")" || return 1
	! grep -Eq 'state rm|taint|force-unlock|-target|fuser -k' <<<"$s"
}

# Moves the copy-back line of Rollback B after the relabel to invert the order.
invert_rollback_b() {
	awk '
		index($0, "/home/agent/ /mnt/agent-host-data-old/") && !done { held = $0; done = 1; next }
		{ print }
		index($0, "e2label \"$NEW_DEV\" agent-host-new") { print held }
	' "$1" >"$BATS_TEST_TMPDIR/operations.md"
}

@test "the shrink runbook covers snapshot, copy, cutover, rollback and retirement" {
	run runbook_ok docs/operations.md
	[ "$status" -eq 0 ]
}

@test "the runbook checks fail when a safeguard is removed or misplaced" {
	local f=docs/operations.md
	mutate $f 'RefuseManualStart=yes' 'X' '    printf'
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'RefuseManualStart=yes' 'X' '  printf'
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'rm -f /run/systemd/system/agent-host-runtime.service.d/53-migration.conf' 'true' '## Shrink the data volume'
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'systemctl show -p RefuseManualStart' 'systemctl is-active' '## Shrink the data volume'
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'alias/agent-host --tag' 'alias/wrong --tag' '## Shrink the data volume'
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'Key=Project,Value=agent-host},' '' "  'ResourceType=volume"
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f '`make down`, wait' 'wait' '## Shrink the data volume'
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	invert_rollback_b $f
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'e2label "$OLD_DEV" agent-host-old' 'true' '## Shrink the data volume'
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'make hold ARGS=3h' 'make hold' '## Shrink the data volume'
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'systemctl stop agent-host-runtime.service' 'systemctl mask --runtime --now agent-host-runtime.service' '## Shrink the data volume'
	run ! runbook_ok "$BATS_TEST_TMPDIR/operations.md"
}

# Prints "<device-variable> <label>" for every ext4 label the shrink runbook in
# $1 sets with `mkfs.ext4 -L <label> "$DEV"` or `e2label "$DEV" <label>`.
runbook_labels() {
	runbook "$1" | sed -nE \
		-e 's/.*mkfs\.ext4 -L ([^[:space:]`"]+) "\$([A-Z_]+)".*/\2 \1/p' \
		-e 's/.*e2label "\$([A-Z_]+)" ([^[:space:]`"]+).*/\1 \2/p'
}

# Succeeds when every runbook label fits in 16 bytes (ext4 truncates longer
# ones) and no temporary label is given to both volumes.
labels_ok() {
	local pairs dev l
	pairs=$(runbook_labels "$1")
	# Step 8 (mkfs), step 12 (two e2label) and Rollback B (two e2label).
	[ "$(grep -c . <<<"$pairs")" -ge 5 ] || return 1
	while read -r dev l; do
		[ -n "$dev" ] && [ -n "$l" ] || return 1
		[ "$(($(printf %s "$l" | wc -c)))" -le 16 ] || return 1
	done <<<"$pairs"
	[ -z "$(awk '$2 != "agent-host-data" { seen[$2] = seen[$2] " " $1 }
		END { for (l in seen) { n = split(seen[l], d, " "); for (i = 2; i <= n; i++) if (d[i] != d[1]) print l } }' <<<"$pairs")" ]
}

@test "runbook ext4 labels fit in 16 bytes and temporary labels are distinct" {
	run labels_ok docs/operations.md
	[ "$status" -eq 0 ]
	run runbook_labels docs/operations.md
	[[ "$output" == *'NEW_DEV agent-host-new'* ]]
	[[ "$output" == *'OLD_DEV agent-host-old'* ]]
}

@test "the label check fails on long or shared temporary labels" {
	local f=docs/operations.md
	# Exactly 16 bytes is accepted.
	mutate $f 'e2label "$OLD_DEV" agent-host-old' 'e2label "$OLD_DEV" agent-host-older'
	run labels_ok "$BATS_TEST_TMPDIR/operations.md"
	[ "$status" -eq 0 ]
	# 17 bytes or the original 19-byte labels are rejected.
	mutate $f 'e2label "$OLD_DEV" agent-host-old' 'e2label "$OLD_DEV" agent-host-oldest'
	run ! labels_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'mkfs.ext4 -L agent-host-new' 'mkfs.ext4 -L agent-host-data-new'
	run ! labels_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'e2label "$NEW_DEV" agent-host-new' 'e2label "$NEW_DEV" agent-host-data-new'
	run ! labels_ok "$BATS_TEST_TMPDIR/operations.md"
	# The same temporary label on both volumes is rejected.
	mutate $f 'e2label "$OLD_DEV" agent-host-old' 'e2label "$OLD_DEV" agent-host-new'
	run ! labels_ok "$BATS_TEST_TMPDIR/operations.md"
	mutate $f 'mkfs.ext4 -L agent-host-new' 'mkfs.ext4 -L agent-host-old'
	run ! labels_ok "$BATS_TEST_TMPDIR/operations.md"
}
