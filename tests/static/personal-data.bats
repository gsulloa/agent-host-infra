#!/usr/bin/env bats
# Personal-data guard (issue #33). Offending samples are assembled at runtime
# so this file never contains them; allowed placeholders appear literally.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	SCAN="$REPO_ROOT/tests/static/personal_data_scan.py"
}

# Fresh repository; nothing is committed because the scanner reads the index.
new_tree() {
	TREE=$(mktemp -d "$BATS_TEST_TMPDIR/tree.XXXXXX")
	git -C "$TREE" init -q
}

# put <relative-path> <content>: write and stage one file in $TREE.
put() {
	mkdir -p "$TREE/$(dirname "$1")"
	printf '%s\n' "$2" >"$TREE/$1"
	git -C "$TREE" add -- "$1"
}

scan_tree() { python3 -I "$SCAN" "$TREE"; }

# rejects <kind> <path> <content> <fragment>: one finding, value never printed.
rejects() {
	new_tree
	put "$2" "$3"
	run ! scan_tree
	[ "$status" -eq 1 ] || return 1
	[[ "$output" == *"$2:1: $1"* ]] || return 1
	[[ "$output" != *"$4"* ]] || return 1
}

@test "tracked files contain no personal data" {
	run python3 -I "$SCAN" "$REPO_ROOT"
	printf '%s\n' "$output"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "local home paths are rejected" {
	u=Users h=home
	rejects local-path docs/guide.md "cd /$u/someone/project" someone
	rejects local-path host/x.sh "cp a /$h/someone/b" someone
}

@test "personal AWS profiles are rejected in every assignment form" {
	p=PROFILE q=profile v=PersonalAdmin
	rejects aws-profile README.md "AWS_$p=$v make setup" "$v"
	rejects aws-profile tests/x.bats "export AWS_$p=$v" "$v"
	rejects aws-profile docs/a.md "aws sts get-caller-identity --$q $v" "$v"
	rejects aws-profile docs/a.md "aws s3 ls --$q=$v" "$v"
	rejects aws-profile scripts/x.py "(['aws', '--$q', '$v'], None)," "$v"
	rejects aws-profile envs/x/providers.tf "  $q = \"$v\"" "$v"
	rejects aws-profile docs/config.md "[$q $v]" "$v"
}

@test "real email addresses are rejected" {
	e=$(printf '%s@%s' jane acme-corp.io)
	rejects email docs/a.md "contact $e" jane
	rejects email tests/x.bats "git -c user.email=$e commit" jane
	rejects email docs/b.md "mailto:$e" jane
}

@test "12-digit account IDs are rejected outside provider lock files" {
	id=$(printf '%s%s' 987654 321098)
	rejects account-id envs/prod/terraform.tfvars "allowed_account_ids = [\"$id\"]" "$id"
	rejects account-id docs/a.md "arn:aws:iam::$id:role/x" "$id"
	rejects account-id tests/fixtures/x.json "{\"Account\": \"$id\"}" "$id"
	new_tree
	put envs/prod/.terraform.lock.hcl "  \"h1:ab/$id+cd=\","
	run scan_tree
	[ "$status" -eq 0 ]
}

@test "instance IDs and Function URLs are rejected" {
	iid="i-$(printf '%s' 0a1b2c3d4e5f60718)"
	rejects instance-id docs/a.md "INSTANCE_ID=$iid" 0a1b2c3d
	furl="$(printf 'a%.0s' {1..32}).lambda-url.us-east-1.on.aws"
	rejects function-url docs/a.md "https://$furl/" "$furl"
}

@test "placeholders, fixtures and hashes are accepted" {
	new_tree
	put docs/ok.md "$(
		cat <<'SAMPLES'
AWS_PROFILE=example make setup
AWS_PROFILE=<perfil> make setup
AWS_PROFILE=<profile> ./bin/agent-host setup
export AWS_PROFILE=FAKE_PROFILE
aws sts get-caller-identity --profile "$AWS_PROFILE"
git -c user.email=ada@example.invalid commit
12345+someone@users.noreply.github.com
git@github.com:org/repo.git https://user:pass@github.com/org/repo.git
icon@2x.png
arn:aws:iam::123456789012:role/example
touch -t 202301010000 hold-until
(if $t > 100000000000 then ($t / 1000) else $t end)
i-fake i-0123456789abcdef0 /home/agent/.config /Users/<usuario>
abc.lambda-url.us-east-1.on.aws
e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
deadbeef123456789012cafe
SAMPLES
	)"
	run scan_tree
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "sibling-issue exclusions stay narrow" {
	u=Users q=profile v=PersonalAdmin
	new_tree
	put .claude/plans/9-x.md "cd /$u/someone"
	put scripts/check-codex.py "(['aws', '--$q', '$v'], None),"
	run scan_tree
	[ "$status" -eq 0 ]
	rejects local-path scripts/check-codex.py "p = '/$u/someone'" someone
	rejects aws-profile scripts/other.py "(['aws', '--$q', '$v'], None)," "$v"
}

@test "untracked and binary files are skipped; bad usage is an error" {
	u=Users
	new_tree
	printf 'cd /%s/someone\n' "$u" >"$TREE/untracked.md"
	printf 'PNG\000/%s/someone\n' "$u" >"$TREE/icon.png"
	git -C "$TREE" add icon.png
	run scan_tree
	[ "$status" -eq 0 ]
	run python3 -I "$SCAN" "$BATS_TEST_TMPDIR/missing"
	[ "$status" -eq 2 ]
	run python3 -I "$SCAN"
	[ "$status" -eq 2 ]
}
