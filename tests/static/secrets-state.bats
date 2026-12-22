#!/usr/bin/env bats
# Secrets never enter the Terraform state (#18): secret SecureStrings are not
# Terraform resources, no data source decrypts project secrets, and the former
# resources are forgotten with removed blocks that never destroy.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

# Prints file:resource.<name> for every aws_ssm_parameter resource whose type
# is not a literal "String" or "StringList", file:data.<name> for every
# aws_ssm_parameter data source that mentions a project secret without
# with_decryption = false, then SSM_BLOCKS=<n>. Brace counting, BSD/GNU awk.
state_secret_violations() {
	local root=$1 file out n rc=0 total=0
	while IFS= read -r file; do
		out=$(awk -v file="$file" '
			function finish() {
				count++
				if (kind == "resource") {
					if (block !~ /[ \t]type[ \t]*=[ \t]*"(String|StringList)"/)
						print file ":resource." name
				} else if (tolower(block) ~ /agent-host|secret|token|session_key|password|api_key/ &&
					block !~ /with_decryption[ \t]*=[ \t]*false/) {
					print file ":data." name
				}
			}
			BEGIN { inblk = 0; count = 0 }
			{
				line = $0
				if (!inblk && line ~ /^[ \t]*(resource|data)[ \t]+"aws_ssm_parameter"[ \t]+"[^"]+"[ \t]*\{/) {
					kind = line; sub(/^[ \t]*/, "", kind); sub(/[ \t].*$/, "", kind)
					name = line; sub(/^[^"]*"aws_ssm_parameter"[ \t]+"/, "", name); sub(/".*$/, "", name)
					inblk = 1; depth = 0; block = ""
				}
				if (inblk) {
					block = block " " line
					t = line; depth += gsub(/\{/, "{", t)
					t = line; depth -= gsub(/\}/, "}", t)
					if (depth <= 0) { finish(); inblk = 0 }
				}
			}
			END { print "SSM_BLOCKS=" count }
		' "$file")
		n=$(printf '%s\n' "$out" | sed -n 's/^SSM_BLOCKS=//p')
		total=$((total + n))
		printf '%s\n' "$out" | grep -v '^SSM_BLOCKS=' && rc=1
	done < <(find "$root/modules" "$root/envs" "$root/bootstrap" -name '*.tf' -not -path '*/.terraform/*' 2>/dev/null)
	echo "SSM_BLOCKS=$total"
	return "$rc"
}

@test "no SecureString is a Terraform resource and no data source decrypts a secret" {
	run state_secret_violations "$REPO_ROOT"
	[ "$status" -eq 0 ]
	n=$(printf '%s\n' "$output" | sed -n 's/^SSM_BLOCKS=//p')
	# config + bundle_key resources and the public AMI data source.
	[ "$n" -ge 3 ]
}

@test "secret scanner flags SecureStrings, non-literal types and decrypting data sources" {
	tmp=$(mktemp -d "$BATS_TEST_TMPDIR/tf.XXXXXX")
	mkdir -p "$tmp/modules/x" "$tmp/envs" "$tmp/bootstrap"
	cat >"$tmp/modules/x/main.tf" <<'TF'
resource "aws_ssm_parameter" "plain" {
  name      = "/a"
  type      = "String"
  data_type = "text"
  value     = "x"
}
TF
	run state_secret_violations "$tmp"
	[ "$status" -eq 0 ]

	cat >>"$tmp/modules/x/main.tf" <<'TF'

resource "aws_ssm_parameter" "wo" {
  name             = "/agent-host/common/gh_token"
  type             = "SecureString"
  value_wo         = "REPLACE_ME"
  value_wo_version = 1
}

resource "aws_ssm_parameter" "dyn" {
  name  = "/b"
  type  = var.t
  value = "x"
}

data "aws_ssm_parameter" "leak" {
  name = "/agent-host/remote-start/token"
}
TF
	run ! state_secret_violations "$tmp"
	[[ "$output" == *":resource.wo"* ]]
	[[ "$output" == *":resource.dyn"* ]]
	[[ "$output" == *":data.leak"* ]]
	[[ "$output" != *":resource.plain"* ]]

	cat >"$tmp/modules/x/main.tf" <<'TF'
resource "aws_ssm_parameter" "wo" {
  name             = "/agent-host/common/gh_token"
  type             = "SecureString"
  value_wo         = "REPLACE_ME"
  value_wo_version = 1
}

resource "aws_ssm_parameter" "dyn" {
  name  = "/b"
  type  = var.t
  value = "x"
}

data "aws_ssm_parameter" "leak" {
  name            = "/agent-host/remote-start/token"
  with_decryption = false
}
TF
	run ! state_secret_violations "$tmp"
	[[ "$output" != *":data.leak"* ]]
}

@test "former secret resources are forgotten, never destroyed" {
	for pair in host:common_secret host:runtime_secret host:remote_start_token \
		control_app:token control_app:session_key; do
		f="modules/${pair%%:*}/ssm.tf"
		block=$(awk -v r="aws_ssm_parameter.${pair#*:}" '
			/^removed[ \t]*\{/ { inb = 1; b = "" }
			inb { b = b "\n" $0 }
			inb && /^\}/ { if (index(b, "from = " r "\n")) print b; inb = 0 }
		' "$f")
		[ -n "$block" ]
		[[ "$block" == *"destroy = false"* ]]
	done
	run ! grep -rnE '(^|[^_a-z])destroy[[:space:]]*=[[:space:]]*true' --include='*.tf' modules envs bootstrap
}

@test "nothing references the forgotten secret resources" {
	run grep -rnE 'aws_ssm_parameter\.(common_secret|runtime_secret|remote_start_token|token|session_key)([^a-z_]|$)' \
		--include='*.tf' modules envs bootstrap
	refs=$(printf '%s\n' "$output" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*from[[:space:]]*=' | grep -v '^$' || true)
	[ -z "$refs" ]
}

@test "secret parameter names stay fixed for IAM and the Lambdas" {
	grep -qE 'remote_start_token_param_name *= *"/agent-host/remote-start/token"' modules/host/ssm.tf
	grep -qF 'var.enable_remote_start ? local.remote_start_token_param_name : null' modules/host/outputs.tf
	grep -qE 'token_param_name *= *"/agent-host/control/token"' modules/control_app/main.tf
	grep -qE 'session_key_param_name *= *"/agent-host/control/session_key"' modules/control_app/main.tf
	grep -qF 'value       = local.token_param_name' modules/control_app/outputs.tf
	grep -qF 'value       = local.session_key_param_name' modules/control_app/outputs.tf
	grep -q 'output "secret_parameter_names"' modules/host/outputs.tf
	grep -q 'output "secret_parameter_names"' envs/prod/outputs.tf
}
