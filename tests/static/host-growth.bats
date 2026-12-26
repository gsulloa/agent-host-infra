#!/usr/bin/env bats
# Volume parking 3/6 (#61): a restored volume can be larger than its snapshot.
# The host grows the data ext4 online at every boot without ever formatting,
# mounting or shrinking, and the guards for a boot without data stay in place.
# Negatives mutate copies in $BATS_TEST_TMPDIR and prove the mutation applied.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	UNIT=host/core/systemd/agent-host-data-grow.service
	HELPER=host/core/bin/agent-host-mount-data
}

# Copies $1 to $BATS_TEST_TMPDIR/<basename> replacing the first occurrence of
# the literal $2 with $3; fails if nothing changed.
mutate() {
	local out="$BATS_TEST_TMPDIR/$(basename "$1")"
	awk -v from="$2" -v to="$3" '
		!done && (i = index($0, from)) > 0 { $0 = substr($0, 1, i - 1) to substr($0, i + length(from)); done = 1 }
		{ print }
	' "$1" >"$out"
	if cmp -s "$1" "$out"; then
		printf 'mutation not applied: %s\n' "$2" >&2
		return 1
	fi
}

unit_ok() {
	grep -qxF 'ExecStart=/opt/agent-host/core/bin/agent-host-mount-data --grow-only' "$1" || return 1
	grep -qxF 'RequiresMountsFor=/home/agent' "$1" || return 1
	grep -qxF 'ConditionPathIsMountPoint=/home/agent' "$1" || return 1
	grep -qxF 'After=home-agent.mount' "$1" || return 1
	grep -qxF 'Type=oneshot' "$1" || return 1
	grep -qxF 'WantedBy=multi-user.target' "$1" || return 1
	! grep -q 'mkfs' "$1" || return 1
	! grep -q 'Before=agent-host-runtime.service' "$1" || return 1
}

fstab_ok() {
	grep -qF "printf 'UUID=%s %s ext4 defaults,nofail 0 2\\n'" "$1"
}

root_growth_ok() {
	! grep -Eq '^[[:space:]]*(growpart|resize_rootfs)[[:space:]]*:' "$1"
}

@test "the grow unit runs grow-only after the data mount and only when mounted" {
	unit_ok "$UNIT"
	mutate "$UNIT" 'ConditionPathIsMountPoint=/home/agent' '# removed'
	run ! unit_ok "$BATS_TEST_TMPDIR/agent-host-data-grow.service"
	mutate "$UNIT" ' --grow-only' ''
	run ! unit_ok "$BATS_TEST_TMPDIR/agent-host-data-grow.service"
	mutate "$UNIT" 'After=home-agent.mount' 'After=home-agent.mount\nBefore=agent-host-runtime.service'
	run ! unit_ok "$BATS_TEST_TMPDIR/agent-host-data-grow.service"
}

@test "provision installs and enables the grow unit" {
	grep -q 'core/systemd/agent-host-data-grow.service' host/core/provision
	grep -q 'systemctl enable agent-host-data-grow.service' host/core/provision
}

@test "runtimes never depend on the grow unit" {
	run ! grep -rq 'agent-host-data-grow' host/runtimes
}

@test "the data fstab entry keeps nofail" {
	fstab_ok "$HELPER"
	mutate "$HELPER" ',nofail' ''
	run ! fstab_ok "$BATS_TEST_TMPDIR/agent-host-mount-data"
}

@test "grow-only exits before the only mkfs" {
	[ "$(grep -c 'mkfs\.ext4' "$HELPER")" -eq 1 ]
	local grow_line mkfs_line
	grow_line=$(grep -n '^if \[\[ "\$mode" == grow \]\]; then$' "$HELPER" | cut -d: -f1)
	mkfs_line=$(grep -n 'mkfs\.ext4 -L' "$HELPER" | cut -d: -f1)
	[ -n "$grow_line" ] && [ -n "$mkfs_line" ] && [ "$grow_line" -lt "$mkfs_line" ]
	# resize2fs is called only from grow_data_fs.
	[ "$(grep -c '^[[:space:]]*resize2fs ' "$HELPER")" -eq 1 ]
	local fn_start fn_end resize_line
	fn_start=$(grep -n '^grow_data_fs() {$' "$HELPER" | cut -d: -f1)
	fn_end=$(awk -v s="$fn_start" 'NR > s && /^}$/ { print NR; exit }' "$HELPER")
	resize_line=$(grep -n '^[[:space:]]*resize2fs ' "$HELPER" | cut -d: -f1)
	[ "$resize_line" -gt "$fn_start" ] && [ "$resize_line" -lt "$fn_end" ]
}

@test "cloud-init keeps the default root growth" {
	root_growth_ok host/cloud-init.yaml.tftpl
	cp host/cloud-init.yaml.tftpl "$BATS_TEST_TMPDIR/cloud-init.yaml.tftpl"
	printf 'resize_rootfs: false\n' >>"$BATS_TEST_TMPDIR/cloud-init.yaml.tftpl"
	run ! root_growth_ok "$BATS_TEST_TMPDIR/cloud-init.yaml.tftpl"
}
