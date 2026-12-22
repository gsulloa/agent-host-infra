#!/usr/bin/env bats
# The host role must not read or decrypt secrets meant for other principals
# (control app, remote start), while keeping the reads the host needs.
bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	IAM=modules/host/iam.tf
	ARN_PREFIX='arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter'
}

# Print the top-level `statement { ... }` block of the host policy with this sid.
statement_block() {
	awk -v sid="$1" '
		/^  statement \{$/ { buf = ""; inb = 1 }
		inb { buf = buf $0 "\n" }
		inb && /^  }$/ {
			inb = 0
			if (buf ~ ("\n    sid +=  *\"" sid "\"\n")) printf "%s", buf
		}' "$IAM"
}

# Sids of every top-level Deny statement, sorted.
deny_sids() {
	awk '
		/^  statement \{$/ { buf = ""; inb = 1 }
		inb { buf = buf $0 "\n" }
		inb && /^  }$/ {
			inb = 0
			if (buf ~ /\n    effect +=  *"Deny"\n/ && match(buf, /sid +=  *"[A-Za-z]+"/)) {
				s = substr(buf, RSTART, RLENGTH); sub(/^sid +=  *"/, "", s); sub(/"$/, "", s); print s
			}
		}' "$IAM" | sort
}

# Quoted strings inside the list assigned to $2 (resources/actions/values).
list_items() {
	awk -v key="$2" '
		$0 ~ ("^ *" key " *= *\\[") { inl = 1 }
		inl { line = $0; while (match(line, /"[^"]*"/)) { print substr(line, RSTART + 1, RLENGTH - 2); line = substr(line, RSTART + RLENGTH) } }
		inl && /\]/ { inl = 0 }' <<<"$1" | sort
}

@test "host role has exactly the expected Deny statements" {
	expected=$(printf '%s\n' DenyControlAppParentPathReads DenyControlAppSecrets \
		DenyDecryptControlAppSecrets DenyDecryptRemoteStartToken DenyRemoteStartToken | sort)
	[ "$(deny_sids)" = "$expected" ]
	# No Deny hides in a dynamic block, where the parser above cannot see it.
	run ! grep -nE 'effect *= *"Deny"' <(awk '/^  dynamic "statement"/,/^  }$/' "$IAM")
}

@test "host role denies reading the remote start token through SSM" {
	b=$(statement_block DenyRemoteStartToken)
	[ -n "$b" ]
	grep -qE '^    effect += "Deny"$' <<<"$b"
	expected_actions=$(printf '%s\n' ssm:GetParameter ssm:GetParameterHistory ssm:GetParameters ssm:GetParametersByPath | sort)
	[ "$(list_items "$b" actions)" = "$expected_actions" ]
	expected_resources=$(printf '%s\n' "$ARN_PREFIX/agent-host/remote-start" "$ARN_PREFIX/agent-host/remote-start/*" | sort)
	[ "$(list_items "$b" resources)" = "$expected_resources" ]
	run ! grep -q 'condition' <<<"$b"
}

@test "host role denies decrypting the remote start token by PARAMETER_ARN" {
	b=$(statement_block DenyDecryptRemoteStartToken)
	[ -n "$b" ]
	grep -qE '^    effect += "Deny"$' <<<"$b"
	[ "$(list_items "$b" actions)" = "kms:Decrypt" ]
	grep -qE '^    resources += \[var\.kms_key_arn\]$' <<<"$b"
	grep -qE 'test += "StringLike"' <<<"$b"
	grep -qE 'variable += "kms:EncryptionContext:PARAMETER_ARN"' <<<"$b"
	[ "$(grep -c 'condition {' <<<"$b")" -eq 1 ]
	expected_values=$(printf '%s\n' "$ARN_PREFIX/agent-host/remote-start" "$ARN_PREFIX/agent-host/remote-start/*" | sort)
	[ "$(list_items "$b" values)" = "$expected_values" ]
}

@test "control app denies keep their scope" {
	b=$(statement_block DenyControlAppSecrets)
	expected=$(printf '%s\n' "$ARN_PREFIX/agent-host/control" "$ARN_PREFIX/agent-host/control/*" | sort)
	[ "$(list_items "$b" resources)" = "$expected" ]
	b=$(statement_block DenyDecryptControlAppSecrets)
	[ "$(list_items "$b" values)" = "$expected" ]
	b=$(statement_block DenyControlAppParentPathReads)
	[ "$(list_items "$b" actions)" = "ssm:GetParametersByPath" ]
	expected=$(printf '%s\n' "$ARN_PREFIX/agent-host" "$ARN_PREFIX/agent-host/" | sort)
	[ "$(list_items "$b" resources)" = "$expected" ]
}

@test "no Deny touches the parameters the host reads" {
	for sid in $(deny_sids); do
		b=$(statement_block "$sid")
		run ! grep -nE 'parameter/agent-host/(config|common|runtime)|parameter/agent-host/\*|parameter/agent-host/remote-start\*|parameter/\*' <<<"$b"
		run ! grep -nE 'kms:ViaService' <<<"$b"
		run ! grep -nE '"\*"' <<<"$b"
	done
	# The host still reads config, common and runtime parameters.
	b=$(statement_block ReadAgentHostParameters)
	grep -qF "\"$ARN_PREFIX/agent-host/*\"" <<<"$b"
	run ! grep -q 'effect' <<<"$b"
}

@test "host scripts never reference the remote start token" {
	run ! grep -rnE 'remote-start|remote_start' host
	grep -qE 'remote_start_token_param_name *= *"/agent-host/remote-start/token"' modules/host/ssm.tf
}
