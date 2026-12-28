#!/usr/bin/env bash
# Print a fingerprint of the working tree (status, tracked diff and untracked
# contents) so the gate can prove it left no changes behind. Ignored files do
# not count. Prints nothing outside a Git work tree.
set -euo pipefail

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || exit 0
git status --porcelain=v1 --untracked-files=all
printf 'diff:%s\n' "$(git diff --binary | cksum)"
untracked=$(
	git ls-files --others --exclude-standard -z |
		while IFS= read -r -d '' file; do
			if [[ -f "$file" ]]; then cat -- "$file"; fi
		done | cksum
)
printf 'untracked:%s\n' "$untracked"
