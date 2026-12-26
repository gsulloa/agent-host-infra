#!/usr/bin/env bats

setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 HELPER="$REPO_ROOT/host/core/bin/agent-host-mount-data"
 export TEST_TMP=$(mktemp -d)
 export AGENT_HOST_ETC="$TEST_TMP/etc" AGENT_HOST_DATA_MOUNTPOINT="$TEST_TMP/home"
 export AGENT_HOST_DATA_FSTAB="$TEST_TMP/fstab" AGENT_HOST_DATA_ATTEMPTS=3 AGENT_HOST_DATA_INTERVAL=0
 export AGENT_HOST_DATA_VOLUME_GB=100 AGENT_HOST_RUN_AS=no-such-agent AGENT_HOST_DRY_RUN=0 DISK_SCENARIO=blank
 mkdir -p "$TEST_TMP/bin" "$AGENT_HOST_ETC"
 : > "$AGENT_HOST_DATA_FSTAB"
 for cmd in lsblk findmnt blkid sleep mkfs.ext4 mount mountpoint systemctl chown id dumpe2fs resize2fs; do
  ln -s "$REPO_ROOT/tests/fixtures/bin/mount-discovery-fake.py" "$TEST_TMP/bin/$cmd"
 done
 unset FAKE_FS_GB RESIZE_SCENARIO
 export PATH="$TEST_TMP/bin:$PATH"
}

teardown() { rm -rf "$TEST_TMP"; }

no_effects() {
 ! grep -Eq '"(mkfs.ext4|mount|systemctl|chown)"' "$TEST_TMP/journal"
 [ ! -s "$AGENT_HOST_DATA_FSTAB" ]
 [ ! -f "$AGENT_HOST_ETC/data-volume.env" ]
}

@test "blank safe disk is formatted once and mounted using its UUID" {
 run "$HELPER"
 [ "$status" -eq 0 ]
 grep -q '^UUID=data-uuid .* ext4 defaults,nofail 0 2$' "$AGENT_HOST_DATA_FSTAB"
 grep -q '^DATA_UUID=data-uuid$' "$AGENT_HOST_ETC/data-volume.env"
 [ "$(grep -c '"mkfs.ext4"' "$TEST_TMP/journal")" -eq 1 ]
 jq -es --arg target "$AGENT_HOST_DATA_MOUNTPOINT" 'any(.[]; . == ["mount", "--source", "UUID=data-uuid", "--target", $target])' "$TEST_TMP/journal"
 ! grep '"mkfs.ext4"' "$TEST_TMP/journal" | grep -q root
}

@test "late attachment is discovered after exactly two sleeps" {
 export DISK_SCENARIO=delayed
 run "$HELPER"
 [ "$status" -eq 0 ]
 [ "$(cat "$TEST_TMP/sleeps")" -eq 2 ]
}

@test "missing attachment exhausts finite attempts without effects" {
 export DISK_SCENARIO=missing
 run "$HELPER"
 [ "$status" -ne 0 ]
 [[ "$output" == *'100 GiB'* && "$output" == *'make provision'* ]]
 [ "$(cat "$TEST_TMP/sleeps")" -eq 2 ]
 no_effects
}

@test "whole disk root is excluded and data disk chosen" {
 export DISK_SCENARIO=whole-root
 run "$HELPER"
 [ "$status" -eq 0 ]
 ! grep '"mkfs.ext4"' "$TEST_TMP/journal" | grep -q root
}

@test "unknown root malformed topology and discovery failure abort safely" {
 for DISK_SCENARIO in unknown-root bad-json bad-mountpoints discovery-error; do
  export DISK_SCENARIO
  run "$HELPER"
  [ "$status" -ne 0 ]
  no_effects
  [ ! -f "$TEST_TMP/sleeps" ]
 done
}

@test "root label and alias to root are rejected even in dry run" {
 export AGENT_HOST_DRY_RUN=1
 for DISK_SCENARIO in root-label alias-root; do
  export DISK_SCENARIO
  run "$HELPER"
  [ "$status" -ne 0 ]
  no_effects
 done
}

@test "multiple empty disks and duplicate labels abort immediately" {
 for DISK_SCENARIO in multiple duplicate-label; do
  export DISK_SCENARIO
  run "$HELPER"
  [ "$status" -ne 0 ]
  no_effects
  [ ! -f "$TEST_TMP/sleeps" ]
 done
}

@test "partitioned signed busy or unprobeable disks are never formatted" {
 for DISK_SCENARIO in children signature hidden-signature busy probe-error; do
  export DISK_SCENARIO
  run "$HELPER"
  [ "$status" -ne 0 ]
  no_effects
  [ ! -f "$TEST_TMP/sleeps" ]
 done
}

@test "existing labeled filesystem mounts without formatting and rerun is idempotent" {
 export DISK_SCENARIO=label
 run "$HELPER"
 [ "$status" -eq 0 ]
 ! grep -q '"mkfs.ext4"' "$TEST_TMP/journal"
 export DISK_SCENARIO=mounted
 run "$HELPER"
 [ "$status" -eq 0 ]
 [ "$(wc -l < "$AGENT_HOST_DATA_FSTAB" | tr -d ' ')" -eq 1 ]
 [ "$(grep -c '"mount"' "$TEST_TMP/journal")" -eq 1 ]
}

@test "unexpected mountpoint filesystem or root bind mount is rejected" {
 export DISK_SCENARIO=wrong-mount
 run "$HELPER"
 [ "$status" -ne 0 ]
 no_effects
}

@test "invalid or excessive wait parameters abort before effects" {
 for AGENT_HOST_DATA_ATTEMPTS in 0 nope 10001; do
  export AGENT_HOST_DATA_ATTEMPTS
  run "$HELPER"
  [ "$status" -ne 0 ]
  [ ! -s "$AGENT_HOST_DATA_FSTAB" ]
 done
 export AGENT_HOST_DATA_ATTEMPTS=3 AGENT_HOST_DATA_INTERVAL=-1
 run "$HELPER"
 [ "$status" -ne 0 ]
}

@test "dry run selects safe disk without effects" {
 export AGENT_HOST_DRY_RUN=true
 run "$HELPER"
 [ "$status" -eq 0 ]
 no_effects
}

@test "stale fstab target fails before formatting or changing config" {
 printf 'UUID=wrong %s ext4 defaults,nofail 0 2\n' "$AGENT_HOST_DATA_MOUNTPOINT" > "$AGENT_HOST_DATA_FSTAB"
 for DISK_SCENARIO in blank label; do
  export DISK_SCENARIO
  run "$HELPER"
  [ "$status" -ne 0 ]
  [[ "$output" == *'fstab data mount points to another filesystem'* ]]
  ! grep -Eq '"(mkfs.ext4|mount|systemctl|chown)"' "$TEST_TMP/journal"
  grep -q '^UUID=wrong ' "$AGENT_HOST_DATA_FSTAB"
  [ ! -f "$AGENT_HOST_ETC/data-volume.env" ]
 done
}

@test "a signature appearing before format aborts without effects" {
 export DISK_SCENARIO=signature-race
 run "$HELPER"
 [ "$status" -ne 0 ]
 [[ "$output" == *'signature appeared'* ]]
 no_effects
}

@test "failed or mismatched mount leaves fstab and state untouched" {
 for DISK_SCENARIO in mount-failure wrong-result; do
  export DISK_SCENARIO
  run "$HELPER"
  [ "$status" -ne 0 ]
  [ ! -s "$AGENT_HOST_DATA_FSTAB" ]
  [ ! -f "$AGENT_HOST_ETC/data-volume.env" ]
  ! grep -q '"mkfs.ext4"' "$TEST_TMP/journal"
 done
}

@test "mounted volume recovers missing fstab and state without remounting" {
 export DISK_SCENARIO=mounted
 run "$HELPER"
 [ "$status" -eq 0 ]
 grep -q '^UUID=data-uuid .* ext4 defaults,nofail 0 2$' "$AGENT_HOST_DATA_FSTAB"
 grep -qx 'DATA_UUID=data-uuid' "$AGENT_HOST_ETC/data-volume.env"
 ! grep -Eq '"(mkfs.ext4|mount)"' "$TEST_TMP/journal"
 run "$HELPER"
 [ "$status" -eq 0 ]
 [ "$(wc -l < "$AGENT_HOST_DATA_FSTAB" | tr -d ' ')" -eq 1 ]
}

@test "mounted volume with correct fstab recovers absent state" {
 export DISK_SCENARIO=mounted
 printf 'UUID=data-uuid %s ext4 defaults,nofail 0 2\n' "$AGENT_HOST_DATA_MOUNTPOINT" > "$AGENT_HOST_DATA_FSTAB"
 run "$HELPER"
 [ "$status" -eq 0 ]
 grep -qx 'DATA_UUID=data-uuid' "$AGENT_HOST_ETC/data-volume.env"
 [ "$(wc -l < "$AGENT_HOST_DATA_FSTAB" | tr -d ' ')" -eq 1 ]
 ! grep -Eq '"(mkfs.ext4|mount)"' "$TEST_TMP/journal"
}

@test "mounted volume rejects conflicting fstab intact including dry run" {
 export DISK_SCENARIO=mounted
 printf 'UUID=wrong %s ext4 defaults,nofail 0 2\n' "$AGENT_HOST_DATA_MOUNTPOINT" > "$AGENT_HOST_DATA_FSTAB"
 printf 'state-before\n' > "$AGENT_HOST_ETC/data-volume.env"
 for AGENT_HOST_DRY_RUN in 0 1; do
  export AGENT_HOST_DRY_RUN
  run "$HELPER"
  [ "$status" -eq 1 ]
  [[ "$output" == *'fstab data mount points to another filesystem'* ]]
  grep -q '^UUID=wrong ' "$AGENT_HOST_DATA_FSTAB"
  [ "$(cat "$AGENT_HOST_ETC/data-volume.env")" = state-before ]
  ! grep -Eq '"(mkfs.ext4|mount|systemctl|chown)"' "$TEST_TMP/journal"
 done
}

@test "mounted volume dry run validates but never persists missing config" {
 export DISK_SCENARIO=mounted AGENT_HOST_DRY_RUN=true
 run "$HELPER"
 [ "$status" -eq 0 ]
 no_effects
}

journal_index() {
 jq -es --arg c "$1" 'map(.[0] == $c) | index(true) // -1' "$TEST_TMP/journal"
}

@test "a restored labeled disk larger than its filesystem grows online keeping label and UUID" {
 export DISK_SCENARIO=label FAKE_FS_GB=30
 run "$HELPER"
 [ "$status" -eq 0 ]
 [[ "$output" == *'growing the data filesystem'* ]]
 jq -es '[.[] | select(. == ["resize2fs", "/dev/data"])] | length == 1' "$TEST_TMP/journal"
 ! grep -q '"mkfs.ext4"' "$TEST_TMP/journal"
 [ "$(journal_index mount)" -ge 0 ]
 [ "$(journal_index mount)" -lt "$(journal_index resize2fs)" ]
}

@test "no resize when the filesystem already fills the disk" {
 export DISK_SCENARIO=label FAKE_FS_GB=100
 run "$HELPER"
 [ "$status" -eq 0 ]
 ! grep -q '"resize2fs"' "$TEST_TMP/journal"
}

@test "a filesystem larger than its disk is refused" {
 export DISK_SCENARIO=label FAKE_FS_GB=120
 run "$HELPER"
 [ "$status" -ne 0 ]
 ! grep -q '"resize2fs"' "$TEST_TMP/journal"
}

@test "resize failure stops with a clear error" {
 export DISK_SCENARIO=label FAKE_FS_GB=30 RESIZE_SCENARIO=fail
 run "$HELPER"
 [ "$status" -ne 0 ]
 [[ "$output" == *'resize2fs failed'* ]]
}

@test "a label or UUID change after resize is reported" {
 export DISK_SCENARIO=label FAKE_FS_GB=30 RESIZE_SCENARIO=uuid-change
 run "$HELPER"
 [ "$status" -ne 0 ]
 [[ "$output" == *'label or UUID changed'* ]]
}

@test "a resize that does not grow is reported" {
 export DISK_SCENARIO=label FAKE_FS_GB=30 RESIZE_SCENARIO=no-grow
 run "$HELPER"
 [ "$status" -ne 0 ]
 [[ "$output" == *'did not grow'* ]]
}

@test "an unreadable superblock aborts before resize" {
 export DISK_SCENARIO=label FAKE_FS_GB=30 RESIZE_SCENARIO=bad-dump
 run "$HELPER"
 [ "$status" -ne 0 ]
 ! grep -q '"resize2fs"' "$TEST_TMP/journal"
}

@test "grow-only grows a mounted volume without touching fstab or state" {
 export DISK_SCENARIO=mounted FAKE_FS_GB=30
 run "$HELPER" --grow-only
 [ "$status" -eq 0 ]
 [ "$(grep -c '"resize2fs"' "$TEST_TMP/journal")" -eq 1 ]
 ! grep -q '"mount"' "$TEST_TMP/journal"
 [ ! -s "$AGENT_HOST_DATA_FSTAB" ]
 [ ! -f "$AGENT_HOST_ETC/data-volume.env" ]
 [ ! -f "$TEST_TMP/sleeps" ]
}

@test "grow-only never formats or mounts" {
 for DISK_SCENARIO in blank missing signature children; do
  export DISK_SCENARIO
  rm -f "$TEST_TMP/journal" "$TEST_TMP/sleeps"
  run "$HELPER" --grow-only
  [ "$status" -ne 0 ]
  no_effects
  ! grep -q '"resize2fs"' "$TEST_TMP/journal"
  [ ! -f "$TEST_TMP/sleeps" ]
 done
}

@test "grow-only refuses an unmounted labeled disk" {
 export DISK_SCENARIO=label FAKE_FS_GB=30
 run "$HELPER" --grow-only
 [ "$status" -ne 0 ]
 ! grep -q '"mount"' "$TEST_TMP/journal"
 ! grep -q '"resize2fs"' "$TEST_TMP/journal"
}

@test "grow-only dry run reports without resizing" {
 export DISK_SCENARIO=mounted FAKE_FS_GB=30 AGENT_HOST_DRY_RUN=1
 run "$HELPER" --grow-only
 [ "$status" -eq 0 ]
 [[ "$output" == *'dry-run: would grow'* ]]
 ! grep -q '"resize2fs"' "$TEST_TMP/journal"
}

@test "labeled disks are accepted whatever the configured size" {
 export AGENT_HOST_DATA_VOLUME_GB=30 DISK_SCENARIO=label FAKE_FS_GB=30
 run "$HELPER"
 [ "$status" -eq 0 ]
 grep -q '"mount"' "$TEST_TMP/journal"
 grep -q '"resize2fs"' "$TEST_TMP/journal"
}

@test "the blank-disk tolerance is not widened" {
 export AGENT_HOST_DATA_VOLUME_GB=30 DISK_SCENARIO=blank
 run "$HELPER"
 [ "$status" -ne 0 ]
 [[ "$output" == *'data disk wait exhausted'* ]]
 ! grep -q '"mkfs.ext4"' "$TEST_TMP/journal"
}

@test "unknown arguments stop before effects" {
 run "$HELPER" --format
 [ "$status" -ne 0 ]
 no_effects
}
