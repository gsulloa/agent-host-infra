#!/usr/bin/env bats
# Plan drift guards: secrets, stopped instance and alert email stay stable.

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

# Prints file:resource for each SecureString aws_ssm_parameter missing a
# lifecycle ignore of value and key_id (exact tokens) or prevent_destroy, then
# SECURESTRING_COUNT=<n>. Heuristic brace-counting parser, BSD/GNU awk safe.
securestring_violations() {
	local root=$1 file rc=0 count=0 out n
	while IFS= read -r file; do
		out=$(awk -v file="$file" '
			function finish(   t, m, list, i, n, ok_v, ok_k, tok) {
				if (block ~ /type[ \t]*=[ \t]*"SecureString"/) {
					count++
					ok_v = 0; ok_k = 0
					if (match(block, /ignore_changes[ \t]*=[ \t]*\[[^]]*\]/)) {
						list = substr(block, RSTART, RLENGTH)
						sub(/^[^[]*\[/, "", list); sub(/\].*$/, "", list)
						gsub(/[ \t,]+/, " ", list)
						n = split(list, tok, " ")
						for (i = 1; i <= n; i++) {
							if (tok[i] == "value") ok_v = 1
							if (tok[i] == "key_id") ok_k = 1
						}
					}
					if (!(ok_v && ok_k) || block !~ /prevent_destroy[ \t]*=[ \t]*true/)
						print file ":" name
				}
			}
			BEGIN { inblk = 0; count = 0 }
			{
				line = $0
				if (!inblk && line ~ /^[ \t]*resource[ \t]+"aws_ssm_parameter"[ \t]+"[^"]+"[ \t]*\{/) {
					name = line
					sub(/^[^"]*"aws_ssm_parameter"[ \t]+"/, "", name); sub(/".*$/, "", name)
					inblk = 1; depth = 0; block = ""
				}
				if (inblk) {
					block = block " " line
					t = line
					depth += gsub(/\{/, "{", t)
					t = line
					depth -= gsub(/\}/, "}", t)
					if (depth <= 0) { finish(); inblk = 0 }
				}
			}
			END { print "SECURESTRING_COUNT=" count }
		' "$file")
		n=$(printf '%s\n' "$out" | sed -n 's/^SECURESTRING_COUNT=//p')
		count=$((count + n))
		printf '%s\n' "$out" | grep -v '^SECURESTRING_COUNT=' && rc=1
	done < <(find "$root/modules" "$root/envs" -name '*.tf' -not -path '*/.terraform/*' 2>/dev/null)
	echo "SECURESTRING_COUNT=$count"
	return "$rc"
}

@test "secret SecureString parameters ignore value and key_id and prevent destroy" {
	run securestring_violations "$REPO_ROOT"
	[ "$status" -eq 0 ]
	count=$(printf '%s\n' "$output" | sed -n 's/^SECURESTRING_COUNT=//p')
	[ "$count" -ge 5 ]
}

@test "SecureString scan detects a missing key_id ignore" {
	tmp=$(mktemp -d)
	mkdir -p "$tmp/modules/x" "$tmp/envs"
	cat >"$tmp/modules/x/main.tf" <<'TF'
resource "aws_ssm_parameter" "plain" {
  name  = "/a"
  type  = "String"
  value = "x"
}

resource "aws_ssm_parameter" "bad" {
  name  = "/b"
  type  = "SecureString"
  value = "REPLACE_ME"
  lifecycle {
    ignore_changes  = [value]
    prevent_destroy = true
  }
}
TF
	run securestring_violations "$tmp"
	[ "$status" -ne 0 ]
	[[ "$output" == *":bad"* ]]
	[[ "$output" != *":plain"* ]]

	# value_wo must not satisfy value.
	sed -i.bak 's/\[value\]/[value_wo, key_id]/' "$tmp/modules/x/main.tf"
	run securestring_violations "$tmp"
	[ "$status" -ne 0 ]
	[[ "$output" == *":bad"* ]]

	sed -i.bak 's/\[value_wo, key_id\]/[value, key_id]/' "$tmp/modules/x/main.tf"
	run securestring_violations "$tmp"
	rm -rf "$tmp"
	[ "$status" -eq 0 ]
}

@test "stopped host plan does not replace the instance" {
	block=$(awk '/resource "aws_instance" "host"/{f=1} f&&/lifecycle \{/{l=1} l{print} l&&/^  \}/{exit}' modules/host/compute.tf)
	[[ "$block" == *"associate_public_ip_address]"* ]]
	[[ "$block" == *"ignore_changes"* ]]
	grep -Eq '^[[:space:]]*associate_public_ip_address[[:space:]]*=[[:space:]]*true' modules/host/compute.tf
	grep -Eq 'map_public_ip_on_launch[[:space:]]*=[[:space:]]*true' modules/network/main.tf
}

@test "host bundle is created before destroy without a dependency cycle" {
	block=$(awk '/resource "aws_s3_object" "host_bundle"/{f=1} f{print} f&&/^}/{exit}' modules/host/bundle.tf)
	[[ "$block" == *"create_before_destroy = true"* ]]
	# The bundle must not depend on the SSM parameter that points at it.
	[[ "$block" != *"aws_ssm_parameter.bundle_key"* ]]
	grep -q 'aws_s3_object.host_bundle.key' modules/host/bundle.tf
}

@test "alert_email stays out of the repo" {
	grep -q 'check "alert_email_configured"' envs/prod/main.tf
	git check-ignore -q envs/prod/local.auto.tfvars
	files=$(git ls-files '*.tf' '*.tfvars')
	run grep -E '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' $files
	[ "$status" -eq 1 ]
}
