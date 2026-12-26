# Shared setup of the offline plans with the real, locked AWS provider
# (stopped-instance.bats #59, activation.bats #64). Loaded with `load helpers`.

# Prepares the provider mirror and CLI config; skips (or fails with STRICT=1)
# when terraform, python3 or the locked provider are missing. Needs REPO_ROOT.
offline_setup() {
	MIRROR="$REPO_ROOT/envs/prod/.terraform/providers"
	AWS_VERSION=$(awk '/provider "registry.terraform.io\/hashicorp\/aws"/ { f = 1 } f && /version *=/ { gsub(/[" ]/, "", $0); sub(/version=/, ""); print; exit }' envs/prod/.terraform.lock.hcl)
	if ! command -v terraform >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1 ||
		[[ -z "$AWS_VERSION" || ! -d "$MIRROR/registry.terraform.io/hashicorp/aws/$AWS_VERSION" ]]; then
		[[ "${STRICT:-0}" != 1 ]] || {
			echo "terraform, python3 and the locked aws provider (terraform -chdir=envs/prod init -backend=false) are required" >&2
			return 1
		}
		skip "terraform, python3 or the locked aws provider in envs/prod/.terraform is missing"
	fi
	export TF_CLI_CONFIG_FILE="$BATS_TEST_TMPDIR/cli.tfrc" TF_IN_AUTOMATION=1 AWS_EC2_METADATA_DISABLED=true
	unset TF_PLUGIN_CACHE_DIR AWS_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
	cat >"$TF_CLI_CONFIG_FILE" <<-CFG
		provider_installation {
		  filesystem_mirror {
		    path    = "$MIRROR"
		    include = ["registry.terraform.io/hashicorp/aws"]
		  }
		}
	CFG
}

# Writes an offline root module in $2 from the aws_instance block of $1, plus the
# optional file $3 (extra top-level blocks such as removed blocks).
instance_fixture() {
	local src=$1 out=$2 extra=${3:-} block check
	mkdir -p "$out"
	block=$(awk 'index($0, "resource \"aws_instance\" \"host\" {") == 1 { f = 1 } f { print } f && /^}/ { exit }' "$src")
	[[ -n "$block" ]] || return 1
	check=$(awk 'index($0, "check \"root_volume_size_applied\" {") == 1 { f = 1 } f { print } f && /^}/ { exit }' "$src")
	[[ -n "$check" ]] || return 1
	block+=$'\n\n'"${check//var.enable_volume_parking/false}"
	block=$(awk '
		/user_data = templatefile\(/ { print "  user_data = \"#cloud-config\\n\""; skip = 1; next }
		skip && /^  \}\)$/ { skip = 0; next }
		skip { next }
		{ print }' <<<"$block")
	block=$(sed -E \
		-e 's#data\.aws_ssm_parameter\.ubuntu\.value#"ami-0123456789abcdef0"#' \
		-e 's#var\.instance_type#"m7g.large"#' \
		-e 's#var\.subnet_id#"subnet-0123456789abcdef0"#' \
		-e 's#var\.security_group_id#"sg-0123456789abcdef0"#' \
		-e 's#aws_iam_instance_profile\.host\.name#"agent-host-host"#' \
		-e 's#one\(aws_key_pair\.host\[\*\]\.key_name\)#null#' \
		-e 's#var\.root_volume_gb#30#' \
		-e 's#var\.kms_key_arn#"arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"#' \
		-e 's#merge\(var\.tags, \{#merge({}, {#' \
		-e 's#\$\{var\.name\}#agent-host#' <<<"$block")
	# Every reference must have been replaced, otherwise the fixture drifted.
	if grep -vE '^[[:space:]]*#' <<<"$block" | sed 's/aws_instance\.host\.//g' | grep -qE '(var|data|local|module)\.|aws_[a-z_]+\.[a-z_]+|templatefile'; then
		echo "unresolved reference in the instance block" >&2
		return 1
	fi
	cat >"$out/main.tf" <<-TF
		terraform {
		  required_providers {
		    aws = { source = "hashicorp/aws", version = "$AWS_VERSION" }
		  }
		}
		provider "aws" {
		  region                      = "us-east-1"
		  access_key                  = "offline-plan-only"
		  secret_key                  = "offline-plan-only"
		  skip_credentials_validation = true
		  skip_requesting_account_id  = true
		  skip_metadata_api_check     = true
		  skip_region_validation      = true
		  endpoints {
		    ec2 = "http://127.0.0.1:9"
		    sts = "http://127.0.0.1:9"
		  }
		}
	TF
	printf '%s\n' "$block" >>"$out/main.tf"
	if [[ -n "$extra" ]]; then printf '\n%s\n' "$(cat "$extra")" >>"$out/main.tf"; fi
	terraform -chdir="$out" init -input=false -no-color >/dev/null
}
