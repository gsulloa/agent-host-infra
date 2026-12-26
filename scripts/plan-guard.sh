#!/usr/bin/env bash
# Read-only check of a saved prod plan for the volume parking activation (#64):
#   terraform -chdir=envs/prod show -json <plan> | scripts/plan-guard.sh apply2|apply3
# Lists every planned change and exits 1 with STOP lines when the plan is not
# what docs/volume-parking-activation.md expects. Never calls AWS or Terraform.
set -euo pipefail

usage() {
	printf 'usage: terraform -chdir=envs/prod show -json <plan> | %s apply2|apply3\n' "$0" >&2
	exit 2
}

[[ $# -eq 1 ]] || usage
phase=$1
case "$phase" in
apply2 | apply3) ;;
*) usage ;;
esac
command -v jq >/dev/null 2>&1 || {
	printf 'STOP: jq is required\n' >&2
	exit 2
}

plan=$(cat)
if ! jq -e '(.format_version | type == "string") and (.resource_changes | type == "array")' >/dev/null 2>&1 <<<"$plan"; then
	printf 'STOP: stdin is not the JSON of a saved plan (terraform show -json <plan>)\n' >&2
	exit 2
fi

# Every planned change, moves included.
jq -r '.resource_changes[]
	| select(.change.actions != ["no-op"] or .previous_address != null)
	| "\(.change.actions | join(",")) \(.address)\(if .previous_address then " (moved from \(.previous_address))" else "" end)"' <<<"$plan"

# shellcheck disable=SC2016 # a jq program, not shell expansions
rules='
def acts: .change.actions;
def stop(m): "STOP: " + m;
def rule_addr: test("^module\\.parking\\[0\\]\\.aws_cloudwatch_event_rule\\.(stopped|reconcile)$");
.resource_changes as $rc
| [
  ($rc[] | select(.address == "module.host.aws_instance.host" and acts != ["no-op"])
     | stop("the instance would change (\(acts | join(",")))")),
  ($rc[] | select(acts | index("delete"))
     | select(($phase == "apply2" and .address == "module.host.aws_s3_object.host_bundle" and acts == ["create", "delete"]) | not)
     | stop("\(.address) would be deleted (\(acts | join(",")))")),
  ($rc[] | select((acts | index("create")) and (.type == "aws_ebs_volume" or .type == "aws_volume_attachment"))
     | stop("\(.address) would create a volume or an attachment")),
  (if $phase == "apply2" then
     ([$rc[] | select(acts == ["forget"]) | .address | sub("\\[0\\]$"; "")] | sort) as $f
     | (if $f == ["module.host.aws_ebs_volume.data_v2", "module.host.aws_volume_attachment.data_v2"] then empty
        else stop("expected to forget only data_v2 and its attachment, got [\($f | join(", "))]") end),
       (if any($rc[]; .address == "module.parking[0].aws_sfn_state_machine.parking" and acts == ["create"]) then empty
        else stop("the parking state machine is not created") end),
       (if any($rc[]; .address == "module.parking[0].aws_dynamodb_table.parking" and acts == ["create"])
           and any($rc[]; .address == "module.parking[0].aws_rbin_rule.cycle_snapshots" and acts == ["create"]) then empty
        else stop("the parking table or the Recycle Bin rule is not created") end),
       (if ([$rc[] | select((.address | rule_addr) and acts == ["create"] and .change.after.state == "DISABLED")] | length) == 2 then empty
        else stop("both parking rules must be created DISABLED: plan with -var=volume_parking_triggers_enabled=false") end),
       (if any($rc[]; .address == "module.host.aws_dlm_lifecycle_policy.daily" and acts == ["update"] and .change.after.state == "DISABLED") then empty
        else stop("the DLM policy is not disabled") end)
   else empty end),
  (if $phase == "apply3" then
     ($rc[] | select(acts != ["no-op"])
        | select((.address | rule_addr) and acts == ["update"] and .change.after.state == "ENABLED" | not)
        | stop("apply 3 only enables the parking rules; unexpected \(acts | join(",")) \(.address)")),
     (if ([$rc[] | select((.address | rule_addr) and acts == ["update"] and .change.after.state == "ENABLED")] | length) == 2 then empty
      else stop("apply 3 must enable both parking rules") end)
   else empty end)
] | .[]'

stops=$(jq -r --arg phase "$phase" "$rules" <<<"$plan")
counts=$(jq -r '[.resource_changes[] | .change.actions]
	| "\(map(select(index("create"))) | length) create, \(map(select(. == ["update"])) | length) update, \(map(select(. == ["forget"])) | length) forget, \(map(select(index("delete"))) | length) delete"' <<<"$plan")
if [[ -n "$stops" ]]; then
	printf '%s\n' "$stops" >&2
	printf 'PLAN-GUARD %s: STOP (%s); do not apply\n' "$phase" "$counts" >&2
	exit 1
fi
printf 'PLAN-GUARD %s: OK (%s)\n' "$phase" "$counts"
