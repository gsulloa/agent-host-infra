#!/usr/bin/env bats
# Relative Markdown links and anchors (issue #34). Samples are built at run time
# in temporary repositories; only the index (tracked or staged files) is read.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	CHECK="$REPO_ROOT/tests/static/md_links_check.py"
}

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

check_tree() { python3 -I "$CHECK" "$TREE"; }

@test "tracked Markdown files have valid relative links and anchors" {
	run python3 -I "$CHECK" "$REPO_ROOT"
	printf '%s\n' "$output"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "a link to a missing file is reported" {
	new_tree
	put docs/a.md "See [guide](nope.md)."
	run ! check_tree
	[ "$status" -eq 1 ]
	[ "$output" = "docs/a.md:1: missing nope.md" ]
}

@test "a link to an existing but untracked file is reported" {
	new_tree
	put README.md "Copy [backend](envs/prod/backend.hcl)."
	mkdir -p "$TREE/envs/prod"
	printf 'bucket = "x"\n' >"$TREE/envs/prod/backend.hcl"
	run ! check_tree
	[ "$status" -eq 1 ]
	[[ "$output" == *"README.md:1: missing envs/prod/backend.hcl"* ]]
}

@test "a missing anchor in another file or the same file is reported" {
	new_tree
	put docs/ops.md "$(printf '# Operations\n\n## Secrets\n')"
	put README.md "$(printf '[ok](docs/ops.md#secrets)\n[bad](docs/ops.md#secret)\n[self](#nowhere)\n')"
	run ! check_tree
	[ "$status" -eq 1 ]
	[[ "$output" == *"README.md:2: anchor docs/ops.md#secret"* ]]
	[[ "$output" == *"README.md:3: anchor #nowhere"* ]]
	[[ "$output" != *"README.md:1:"* ]]
}

@test "links that leave the repository are reported" {
	new_tree
	put docs/a.md "[up](../../elsewhere.md)"
	run ! check_tree
	[ "$status" -eq 1 ]
	[[ "$output" == *"docs/a.md:1: outside ../../elsewhere.md"* ]]
}

@test "reference definitions and images are checked" {
	new_tree
	put README.md "$(printf '![logo](img/logo.png)\n\n[ref]: docs/missing.md\n')"
	run ! check_tree
	[ "$status" -eq 1 ]
	[[ "$output" == *"README.md:1: missing img/logo.png"* ]]
	[[ "$output" == *"README.md:3: missing docs/missing.md"* ]]
}

@test "valid links, external URLs, code and GitHub anchors are accepted" {
	new_tree
	put docs/ops.md "$(
		cat <<'DOC'
# Operations
## First-use acceptance (human)
## `manifest.env`
## Alcance de las restricciones
## Cost
## Cost
DOC
	)"
	put src/tool.sh "echo hi"
	put README.md "$(
		cat <<'DOC'
[ops](docs/ops.md) [dir](src) [dir2](src/) [file](./src/tool.sh "title")
[a](docs/ops.md#first-use-acceptance-human) [b](docs/ops.md#manifestenv)
[c](docs/ops.md#alcance-de-las-restricciones) [d](docs/ops.md#cost-1)
[web](https://example.com/x.md) [mail](mailto:a@example.invalid) [proto](//example.com)
[angle](<docs/ops.md>) [root](/docs/ops.md)
Inline `[not](checked.md)` code.
```sh
[not](checked-either.md)
```
DOC
	)"
	put docs/b.md "[back](../README.md) [self](#heading) and [ops](ops.md#cost)

## Heading"
	run check_tree
	printf '%s\n' "$output"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "bad usage and a non-repository are errors" {
	run python3 -I "$CHECK"
	[ "$status" -eq 2 ]
	run python3 -I "$CHECK" "$BATS_TEST_TMPDIR/missing"
	[ "$status" -eq 2 ]
	mkdir -p "$BATS_TEST_TMPDIR/plain"
	GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR" run python3 -I "$CHECK" "$BATS_TEST_TMPDIR/plain"
	[ "$status" -eq 2 ]
}
