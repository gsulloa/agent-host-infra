#!/usr/bin/env bats
# Volume parking 6/6 (#64): docs/volume-parking-activation.md stays in sync with
# scripts/plan-guard.sh and keeps its safeguards: the activation plans run with
# the triggers off, the rendered state machine is validated, the irreversible
# steps are marked and every apply uses a saved, guarded plan. Negatives mutate a
# copy of the runbook and always prove the mutation applied.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	DOC=docs/volume-parking-activation.md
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

# Succeeds when runbook $1 agrees with the guard phases, plans with the
# triggers off, validates the state machine, marks the irreversible steps and
# only applies saved plans.
runbook_ok() {
	local doc=$1 phases p step3
	grep -q 'scripts/plan-guard.sh apply2' "$doc" || return 1
	grep -q 'scripts/plan-guard.sh apply3' "$doc" || return 1
	# Phases the script accepts: the `apply2 | apply3` pattern of its case.
	phases=$(sed -nE 's/^(apply[0-9]+( \| apply[0-9]+)*\)) ;;$/\1/p' scripts/plan-guard.sh | tr -d ') ' | tr '|' ' ')
	[[ -n "$phases" ]] || return 1
	while read -r p; do
		[[ " $phases " == *" $p "* ]] || return 1
	done < <(grep -oE 'plan-guard\.sh apply[0-9]+' "$doc" | awk '{ print $2 }')
	step3=$(awk '/^## 3\. / { f = 1; next } /^## / { f = 0 } f' "$doc")
	[[ -n "$step3" ]] || return 1
	grep -E '^tfp plan ' <<<"$step3" | grep -qv 'volume_parking_triggers_enabled=false' && return 1
	grep -qE '^tfp plan .*volume_parking_triggers_enabled=false' <<<"$step3" || return 1
	grep -q 'validate-state-machine-definition' "$doc" || return 1
	# The three irreversible steps: Apply 2 in Terraform, the first park, the DLM cleanup.
	grep -qF '**IRREVERSIBLE in Terraform:**' "$doc" || return 1
	grep -qF '**IRREVERSIBLE:** the first park' "$doc" || return 1
	grep -qF '8.3 **IRREVERSIBLE:**' "$doc" || return 1
	grep -qE '^tfp apply "\$WORK/' "$doc" || return 1
	# No apply of anything but a saved plan file, and no state surgery.
	if grep -E 'tfp apply' "$doc" | grep -qv 'tfp apply "\$WORK/'; then return 1; fi
	if grep -qE -e '-auto-approve|terraform destroy|state rm|state mv|taint|force-unlock|[[:space:]]import[[:space:]]' "$doc"; then return 1; fi
	grep -q '<profile>' "$doc" || return 1
	grep -q '<email>' "$doc"
}

@test "the activation runbook agrees with the plan guard and keeps its safeguards" {
	run runbook_ok "$DOC"
	[ "$status" -eq 0 ]
}

@test "the runbook check fails when a safeguard is removed or added" {
	mutate "$DOC" 'tfp plan -input=false -var=volume_parking_triggers_enabled=false -out="$WORK/apply2.tfplan"' 'tfp plan -input=false -out="$WORK/apply2.tfplan"'
	run ! runbook_ok "$BATS_TEST_TMPDIR/volume-parking-activation.md"
	mutate "$DOC" 'scripts/plan-guard.sh apply3' 'scripts/plan-guard.sh apply9'
	run ! runbook_ok "$BATS_TEST_TMPDIR/volume-parking-activation.md"
	{ cat "$DOC"; printf '\ntfp apply -auto-approve\n'; } >"$BATS_TEST_TMPDIR/volume-parking-activation.md"
	run ! runbook_ok "$BATS_TEST_TMPDIR/volume-parking-activation.md"
	mutate "$DOC" '**IRREVERSIBLE in Terraform:**' '**Careful in Terraform:**'
	run ! runbook_ok "$BATS_TEST_TMPDIR/volume-parking-activation.md"
	mutate "$DOC" '8.3 **IRREVERSIBLE:**' '8.3 **Careful:**'
	run ! runbook_ok "$BATS_TEST_TMPDIR/volume-parking-activation.md"
	sed 's/validate-state-machine-definition/describe-state-machine/g' "$DOC" >"$BATS_TEST_TMPDIR/volume-parking-activation.md"
	run ! runbook_ok "$BATS_TEST_TMPDIR/volume-parking-activation.md"
}
