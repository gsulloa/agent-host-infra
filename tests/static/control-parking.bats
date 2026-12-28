#!/usr/bin/env bats
# Volume parking 4/6 (#62): the dashboard experience. Guards for the pure Python
# helpers, the one-shot schedule, the scoped IAM of the control app and of the
# Scheduler role, the flag gating and the PWA and host pieces. Negatives mutate a
# copy of the file in $BATS_TEST_TMPDIR and always prove the mutation applied.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	export PYTHONDONTWRITEBYTECODE=1
	SCHED_TF="modules/control_app/scheduler.tf"
}

# Replaces the first occurrence of the literal $2 in the copy $1 with $3.
mutate() {
	python3 -I - "$1" "$2" "$3" <<'PY'
import sys
path, old, new = sys.argv[1:4]
text = open(path).read()
if old not in text:
    sys.exit("mutation not applied: " + old)
open(path, "w").write(text.replace(old, new, 1))
PY
}

# Prints the top-level block of file $1 whose first line starts with $2.
tf_block() {
	awk -v hdr="$2" 'index($0, hdr) == 1 { f = 1 } f { print } f && /^}/ { exit }' "$1"
}

@test "parking core and endpoint tests pass without bytecode" {
	run python3 tests/static/control_parking_core_test.py
	[ "$status" -eq 0 ]
	run python3 tests/static/control_parking_test.py
	[ "$status" -eq 0 ]
	[ ! -d lambda/control/__pycache__ ]
	[ ! -d tests/static/__pycache__ ]
}

@test "parking.py stays pure" {
	run ! grep -nE '^\s*(import|from)\s+(boto3|botocore)' lambda/control/parking.py
	run ! grep -nE '\bopen\(|os\.environ|urllib|socket|subprocess' lambda/control/parking.py
}

# The schedule is one-shot, UTC, self-deleting and built from fixed fields.
sched_ok() {
	local ops=$1 parking=$2
	grep -qF 'ScheduleExpressionTimezone="UTC"' "$ops" || return 1
	grep -qF 'ActionAfterCompletion="DELETE"' "$ops" || return 1
	grep -qF 'FlexibleTimeWindow={"Mode": "OFF"}' "$ops" || return 1
	grep -qF 'Name=parking.SCHEDULE_NAME' "$ops" || return 1
	grep -qF 'SCHEDULE_NAME = "start-once"' "$parking" || return 1
	! grep -nE 'rate\(|cron\(' "$ops" >/dev/null || return 1
}

@test "schedules are one-shot, UTC, self-deleting and fixed" {
	local ops=lambda/control/ops.py parking=lambda/control/parking.py
	sched_ok "$ops" "$parking"
	run ! grep -nE 'rate\(|cron\(' "$ops"

	cp "$ops" "$BATS_TEST_TMPDIR/ops.py"
	mutate "$BATS_TEST_TMPDIR/ops.py" 'ActionAfterCompletion="DELETE"' 'ActionAfterCompletion="NONE"'
	run ! sched_ok "$BATS_TEST_TMPDIR/ops.py" "$parking"

	cp "$ops" "$BATS_TEST_TMPDIR/ops.py"
	mutate "$BATS_TEST_TMPDIR/ops.py" 'ScheduleExpressionTimezone="UTC"' 'ScheduleExpressionTimezone=body'
	run ! sched_ok "$BATS_TEST_TMPDIR/ops.py" "$parking"

	cp "$ops" "$BATS_TEST_TMPDIR/ops.py"
	mutate "$BATS_TEST_TMPDIR/ops.py" 'FlexibleTimeWindow={"Mode": "OFF"}' 'FlexibleTimeWindow={"Mode": "FLEXIBLE", "MaximumWindowInMinutes": 60}'
	run ! sched_ok "$BATS_TEST_TMPDIR/ops.py" "$parking"
}

@test "schedule and reconcile inputs are fixed" {
	grep -q '"requested_by": "schedule"' lambda/control/ops.py
	grep -qF 'RECONCILE_INPUT = json.dumps({"action": "reconcile", "trigger": "manual"}' lambda/control/ops.py
	run ! grep -nE '(create_schedule|start_execution)\([^)]*(body|event|_parse_body)' lambda/control/*.py
	# The request body never reaches the Scheduler or Step Functions input.
	run ! grep -nE 'Input=.*(body|event)' lambda/control/ops.py
}

# The Scheduler role may only start the parking state machine.
role_ok() {
	local file=$1 policy trust
	policy=$(tf_block "$file" 'resource "aws_iam_role_policy" "scheduler"')
	trust=$(tf_block "$file" 'resource "aws_iam_role" "scheduler"')
	grep -qF '"states:StartExecution"' <<<"$policy" || return 1
	grep -qF 'Resource = var.parking_state_machine_arn' <<<"$policy" || return 1
	! grep -qE 'states:\*|"\*"|ec2:|iam:' <<<"$policy" || return 1
	grep -qF 'scheduler.amazonaws.com' <<<"$trust" || return 1
	grep -qF 'aws:SourceAccount' <<<"$trust" || return 1
	grep -qF 'aws:SourceArn' <<<"$trust" || return 1
}

@test "the scheduler role can only start the parking state machine" {
	role_ok "$SCHED_TF"

	cp "$SCHED_TF" "$BATS_TEST_TMPDIR/s.tf"
	mutate "$BATS_TEST_TMPDIR/s.tf" 'Resource = var.parking_state_machine_arn' 'Resource = "*"'
	run ! role_ok "$BATS_TEST_TMPDIR/s.tf"

	cp "$SCHED_TF" "$BATS_TEST_TMPDIR/s.tf"
	mutate "$BATS_TEST_TMPDIR/s.tf" 'ArnLike      = { "aws:SourceArn" = local.schedule_arns_in_grp }' ''
	run ! role_ok "$BATS_TEST_TMPDIR/s.tf"

	cp "$SCHED_TF" "$BATS_TEST_TMPDIR/s.tf"
	mutate "$BATS_TEST_TMPDIR/s.tf" 'Action   = ["states:StartExecution"]' 'Action   = ["states:StartExecution", "ec2:StartInstances"]'
	run ! role_ok "$BATS_TEST_TMPDIR/s.tf"
}

# The control app policy of the parking UX stays scoped.
ux_ok() {
	local ux
	ux=$(tf_block "$1" 'resource "aws_iam_role_policy" "parking_ux"')
	[[ -n "$ux" ]] || return 1
	grep -qF 'dynamodb:LeadingKeys' <<<"$ux" || return 1
	grep -qF 'iam:PassedToService' <<<"$ux" || return 1
	grep -qF 'Resource = local.schedule_arn_prefix' <<<"$ux" || return 1
	grep -qF '"scheduler:CreateSchedule", "scheduler:GetSchedule", "scheduler:DeleteSchedule"' <<<"$ux" || return 1
	! grep -qE 'scheduler:\*|dynamodb:\*|dynamodb:(PutItem|UpdateItem|DeleteItem|Scan)|ec2:(Create|Delete|Modify|Run|Start)|iam:(Create|Put|Attach)' <<<"$ux" || return 1
}

@test "the control app parking policy is scoped" {
	ux_ok "$SCHED_TF"

	cp "$SCHED_TF" "$BATS_TEST_TMPDIR/s.tf"
	mutate "$BATS_TEST_TMPDIR/s.tf" 'Condition = { StringEquals = { "iam:PassedToService" = "scheduler.amazonaws.com" } }' ''
	run ! ux_ok "$BATS_TEST_TMPDIR/s.tf"

	cp "$SCHED_TF" "$BATS_TEST_TMPDIR/s.tf"
	mutate "$BATS_TEST_TMPDIR/s.tf" 'Resource = local.schedule_arn_prefix' 'Resource = "*"'
	run ! ux_ok "$BATS_TEST_TMPDIR/s.tf"

	cp "$SCHED_TF" "$BATS_TEST_TMPDIR/s.tf"
	mutate "$BATS_TEST_TMPDIR/s.tf" '"dynamodb:GetItem", "dynamodb:Query"' '"dynamodb:GetItem", "dynamodb:Query", "dynamodb:PutItem"'
	run ! ux_ok "$BATS_TEST_TMPDIR/s.tf"

	cp "$SCHED_TF" "$BATS_TEST_TMPDIR/s.tf"
	mutate "$BATS_TEST_TMPDIR/s.tf" 'Action    = ["iam:PassRole"]' 'Action    = ["iam:PassRole", "iam:CreateRole"]'
	run ! ux_ok "$BATS_TEST_TMPDIR/s.tf"
}

# Every resource of scheduler.tf and the environment merge are behind the flag.
flag_ok() {
	local sched=$1 main=$2 name
	for name in 'resource "aws_scheduler_schedule_group" "parking"' 'resource "aws_iam_role" "scheduler"' \
		'resource "aws_iam_role_policy" "scheduler"' 'resource "aws_iam_role_policy" "parking_ux"'; do
		tf_block "$sched" "$name" | grep -qF 'count = var.volume_parking_enabled ? 1 : 0' || return 1
	done
	[[ $(grep -c '^resource ' "$sched") -eq 4 ]] || return 1
	grep -qF 'var.volume_parking_enabled ? local.parking_ux_env : {},' "$main" || return 1
	grep -qF 'aws_iam_role_policy.parking_ux,' "$main" || return 1
}

@test "every parking UX resource and env key is behind the flag" {
	flag_ok "$SCHED_TF" modules/control_app/main.tf

	cp "$SCHED_TF" "$BATS_TEST_TMPDIR/s.tf"
	mutate "$BATS_TEST_TMPDIR/s.tf" 'count = var.volume_parking_enabled ? 1 : 0' 'count = 1'
	run ! flag_ok "$BATS_TEST_TMPDIR/s.tf" modules/control_app/main.tf

	cp modules/control_app/main.tf "$BATS_TEST_TMPDIR/main.tf"
	mutate "$BATS_TEST_TMPDIR/main.tf" 'var.volume_parking_enabled ? local.parking_ux_env : {},' 'local.parking_ux_env,'
	run ! flag_ok "$SCHED_TF" "$BATS_TEST_TMPDIR/main.tf"

	cp "$SCHED_TF" "$BATS_TEST_TMPDIR/s.tf"
	printf '\nresource "aws_scheduler_schedule" "extra" {\n  name = "x"\n}\n' >>"$BATS_TEST_TMPDIR/s.tf"
	run ! flag_ok "$BATS_TEST_TMPDIR/s.tf" modules/control_app/main.tf
}

@test "prod wires the parking UX" {
	local block
	block=$(tf_block envs/prod/main.tf 'module "control_app"')
	grep -qF 'parking_table_name        = one(module.parking[*].table_name)' <<<"$block"
	grep -qF 'parking_table_arn         = one(module.parking[*].table_arn)' <<<"$block"
	grep -qF 'ready_email_enabled       = var.alert_email != null' <<<"$block"
	grep -Eq '^volume_init_usd_per_gib[[:space:]]*=[[:space:]]*0\.0036[[:space:]]*$' envs/prod/terraform.tfvars
	grep -q 'default     = null' <(tf_block envs/prod/variables.tf 'variable "volume_init_usd_per_gib"')
}

# Succeeds when price $2 is the us-east-1 EBS volume initialization price of the tier of rate $1 (MiB/s).
tier_ok() {
	if (($1 > 200)); then [[ "$2" == 0.0036 ]]; else [[ "$2" == 0.0024 ]]; fi
}

@test "the fast start price matches the EBS tier of the fast start rate" {
	local rate price
	rate=$(tf_block modules/control_app/variables.tf 'variable "fast_start_rate_mibps" {' |
		sed -nE 's/^[[:space:]]*default[[:space:]]*=[[:space:]]*([0-9]+)[[:space:]]*$/\1/p')
	price=$(sed -nE 's/^volume_init_usd_per_gib[[:space:]]*=[[:space:]]*([0-9.]+)[[:space:]]*$/\1/p' envs/prod/terraform.tfvars)
	[[ -n "$rate" && -n "$price" ]]
	! grep -q 'fast_start_rate_mibps' envs/prod/main.tf
	tier_ok "$rate" "$price"
	run ! tier_ok 300 0.0024
	run ! tier_ok 150 0.0036
	grep -q 'https://aws.amazon.com/ebs/pricing/' envs/prod/terraform.tfvars
}

# The PWA ids of the parking UX exist in the HTML and are used by the script.
pwa_ok() {
	local html=$1 js=$2 id
	grep -q 'datetime-local' "$html" || return 1
	grep -qF 'Intl.DateTimeFormat().resolvedOptions().timeZone' "$js" || return 1
	for id in steps-start steps-stop phase-progress eta fast-wrap fast-toggle fast-note parking-error \
		parking-error-title parking-error-detail retry-start reconcile-btn card-schedule schedule-current \
		schedule-form schedule-at schedule-fast schedule-create schedule-cancel schedule-note card-data \
		data-state last-backup data-size root-size cycle-cost last-cycle-cost parked-monthly ready-email; do
		grep -q "id=\"$id\"" "$html" || return 1
		grep -q "\"$id\"" "$js" || return 1
	done
	for id in restoring attaching booting waiting_host ready stopping backing_up parked; do
		grep -q "id=\"step-$id\"" "$html" || return 1
	done
	! grep -nE 'innerHTML|outerHTML|insertAdjacentHTML|localStorage|sessionStorage|https?://' "$js" >/dev/null || return 1
}

@test "new PWA code keeps the injection and storage rules" {
	local html=lambda/control/static/index.html js=lambda/control/static/app.js
	pwa_ok "$html" "$js"
	run ! grep -nE '\sstyle=|\son[a-z]+=|https?://' "$html"
	version=$(sed -n 's/^APP_VERSION = "\(.*\)"/\1/p' lambda/control/app.py)
	[ "$version" = 6 ]
	grep -q "const CACHE = \"ah-v${version}\";" lambda/control/static/sw.js

	cp "$js" "$BATS_TEST_TMPDIR/app.js"
	mutate "$BATS_TEST_TMPDIR/app.js" 'text("eta", message);' 'el("eta").innerHTML = message;'
	run ! pwa_ok "$html" "$BATS_TEST_TMPDIR/app.js"

	cp "$js" "$BATS_TEST_TMPDIR/app.js"
	mutate "$BATS_TEST_TMPDIR/app.js" 'Intl.DateTimeFormat().resolvedOptions().timeZone' '"UTC"'
	run ! pwa_ok "$html" "$BATS_TEST_TMPDIR/app.js"
}

# Start feedback (#73): optimistic pending state, 3 s confirmation polling, no double start.
feedback_ok() {
	local html=$1 js=$2 css=$3 id handler
	grep -qF 'const START_PENDING_TIMEOUT_MS = 90000;' "$js" || return 1
	grep -qF 'const START_CONFIRM_POLL_S = 3;' "$js" || return 1
	grep -qF 'button.dataset.busy = "1";' "$js" || return 1
	handler=$(awk '/el\("primary-btn"\)\.addEventListener/ { f = 1 } f { print } f && /^    }\);/ { exit }' "$js")
	grep -qF 'if (app.pending || app.busy) {' <<<"$handler" || return 1
	grep -qF 's.cost.model === "parked"' "$js" || return 1
	handler=$(awk '/el\("retry-start"\)\.addEventListener/ { f = 1 } f { print } f && /^    }\);/ { exit }' "$js")
	grep -qF 'if (app.pending || app.busy) {' <<<"$handler" || return 1
	grep -qF '!app.busy && !app.pending && wantsStart()' "$js" || return 1
	grep -qF 'return !base ||' "$js" || return 1
	grep -qF 'return START_CONFIRM_POLL_S;' "$js" || return 1
	for id in cost-parked cost-running cost-note volumes-hourly hourly-label ebs-monthly-label; do
		grep -qF "id=\"$id\"" "$html" || return 1
		grep -qF "\"$id\"" "$js" || return 1
	done
	grep -qE 'id="phase"[^>]*aria-live="polite"' "$html" || return 1
	grep -qF 'prefers-reduced-motion' "$css" || return 1
	grep -qF '@keyframes ah-spin' "$css" || return 1
	! grep -nE 'innerHTML|outerHTML|insertAdjacentHTML|localStorage|sessionStorage|setInterval' "$js" >/dev/null || return 1
	! grep -nE '\sstyle=|\son[a-z]+=' "$html" >/dev/null || return 1
}

# The parked branch of /api/status must not publish the always-on EBS figure.
cost_model_ok() {
	local app=$1 branch
	branch=$(awk '/^    if cfg\["parking_arn"\]:/ { f = 1 } f { print } f && /^    else:/ { exit }' "$app")
	grep -qF '"model": "parked"' <<<"$branch" || return 1
	grep -qF '"volumes_hourly_usd"' <<<"$branch" || return 1
	! grep -qF 'ebs_monthly_usd_estimate' <<<"$branch" || return 1
	grep -qF '"model": "always_on"' "$app" || return 1
}

@test "start feedback and cost model guards" {
	local html=lambda/control/static/index.html js=lambda/control/static/app.js css=lambda/control/static/app.css
	local app=lambda/control/app.py
	feedback_ok "$html" "$js" "$css"
	cost_model_ok "$app"

	cp "$js" "$BATS_TEST_TMPDIR/app.js"
	mutate "$BATS_TEST_TMPDIR/app.js" 'if (app.pending || app.busy) {' 'if (app.busy) {'
	run ! feedback_ok "$html" "$BATS_TEST_TMPDIR/app.js" "$css"

	cp "$js" "$BATS_TEST_TMPDIR/app.js"
	mutate "$BATS_TEST_TMPDIR/app.js" 'el("retry-start").addEventListener("click", () => {
      if (app.pending || app.busy) {' 'el("retry-start").addEventListener("click", () => {
      if (app.busy) {'
	run ! feedback_ok "$html" "$BATS_TEST_TMPDIR/app.js" "$css"

	cp "$js" "$BATS_TEST_TMPDIR/app.js"
	mutate "$BATS_TEST_TMPDIR/app.js" '!app.busy && !app.pending && wantsStart()' '!app.busy && wantsStart()'
	run ! feedback_ok "$html" "$BATS_TEST_TMPDIR/app.js" "$css"

	cp "$js" "$BATS_TEST_TMPDIR/app.js"
	mutate "$BATS_TEST_TMPDIR/app.js" 'return !base ||' 'return true ||'
	run ! feedback_ok "$html" "$BATS_TEST_TMPDIR/app.js" "$css"

	cp "$css" "$BATS_TEST_TMPDIR/app.css"
	mutate "$BATS_TEST_TMPDIR/app.css" 'prefers-reduced-motion' 'prefers-color-scheme'
	run ! feedback_ok "$html" "$js" "$BATS_TEST_TMPDIR/app.css"

	cp "$js" "$BATS_TEST_TMPDIR/app.js"
	mutate "$BATS_TEST_TMPDIR/app.js" 'text("cost-parked", parkedText);' 'el("cost-parked").innerHTML = parkedText;'
	run ! feedback_ok "$html" "$BATS_TEST_TMPDIR/app.js" "$css"

	cp "$js" "$BATS_TEST_TMPDIR/app.js"
	mutate "$BATS_TEST_TMPDIR/app.js" 'return START_CONFIRM_POLL_S;' 'return 30;'
	run ! feedback_ok "$html" "$BATS_TEST_TMPDIR/app.js" "$css"

	cp "$html" "$BATS_TEST_TMPDIR/index.html"
	mutate "$BATS_TEST_TMPDIR/index.html" 'aria-live="polite"' ''
	run ! feedback_ok "$BATS_TEST_TMPDIR/index.html" "$js" "$css"

	cp "$app" "$BATS_TEST_TMPDIR/app.py"
	mutate "$BATS_TEST_TMPDIR/app.py" '"model": "parked",' '"model": "parked", "ebs_monthly_usd_estimate": 1,'
	run ! cost_model_ok "$BATS_TEST_TMPDIR/app.py"
}

# The ready notifier is a non-blocking unit that only publishes through notify_once.
unit_ok() {
	local unit=$1
	grep -qx 'Type=simple' "$unit" || return 1
	grep -qx 'After=agent-host-runtime.service network-online.target' "$unit" || return 1
	grep -qx 'WantedBy=multi-user.target' "$unit" || return 1
	! grep -qE '^(Before|Requires|BindsTo|PartOf)=' "$unit" || return 1
}

@test "the ready notifier is a non-blocking unit that only publishes through notify_once" {
	local unit=host/core/systemd/agent-host-ready-notify.service
	local script=host/core/bin/agent-host-ready-notify
	unit_ok "$unit"
	[ -x "$script" ]

	cp "$unit" "$BATS_TEST_TMPDIR/u.service"
	mutate "$BATS_TEST_TMPDIR/u.service" 'Type=simple' 'Type=oneshot'
	run ! unit_ok "$BATS_TEST_TMPDIR/u.service"

	cp "$unit" "$BATS_TEST_TMPDIR/u.service"
	mutate "$BATS_TEST_TMPDIR/u.service" 'Wants=network-online.target' 'Wants=network-online.target
Before=agent-host-runtime.service'
	run ! unit_ok "$BATS_TEST_TMPDIR/u.service"

	grep -q 'agent-host-ready-notify.service' host/core/provision
	grep -q 'systemctl enable agent-host-ready-notify.service' host/core/provision
	run ! grep -rq 'agent-host-ready-notify' host/runtimes
	grep -q 'notify_once "ready-' "$script"
	run ! grep -nE 'aws_cli|aws (ec2|ssm|s3|sns)|(^|[^a-z_])eval([^a-z_]|$)' "$script"
	run ! grep -nE 'echo .*\$ds|printf .*\$ds' "$script"
}

@test "no new IAM on the host" {
	run ! grep -nE 'scheduler:|states:|dynamodb:' modules/host/iam.tf
	local block
	block=$(awk '/sid += "PublishAgentHostAlerts"/ { f = 1 } f { print } f && /^  }$/ { exit }' modules/host/iam.tf)
	grep -qF 'actions   = ["sns:Publish"]' <<<"$block"
	grep -qF 'resources = [aws_sns_topic.alerts.arn]' <<<"$block"
}
