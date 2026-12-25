#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
strict=${STRICT:-0}
mode=${1:-check}
missing=0
applicable=0

available() {
	if command -v "$1" >/dev/null 2>&1; then
		return 0
	fi
	printf 'AVISO: falta %s; comprobación omitida\n' "$1" >&2
	if [[ "$strict" == 1 ]]; then
		missing=1
	fi
	return 1
}

# Exclude generated caches and Git metadata; preserve whitespace in paths.
# Besides *.sh/*.bash, include extensionless executables that start with a
# shell shebang (bin/agent-host, host/core/provision, host/core/bin/*).
tf_dirs=()
shell_files=()
while IFS= read -r -d '' file; do
	case "$file" in
	*.tf)
		dir=$(dirname "$file")
		found=0
		for existing in "${tf_dirs[@]+"${tf_dirs[@]}"}"; do
			[[ "$existing" != "$dir" ]] || found=1
		done
		if [[ "$found" == 0 ]]; then tf_dirs+=("$dir"); fi
		;;
	*.sh | *.bash) shell_files+=("$file") ;;
	*)
		# Only extensionless files are candidates; inspect the shebang.
		if [[ "$(basename "$file")" != *.* ]]; then
			first_line=""
			IFS= read -r first_line <"$file" || true
			case "$first_line" in
			'#!/usr/bin/env bash' | '#!/usr/bin/env bash '* | '#!/bin/bash' | '#!/bin/bash '* | '#!/usr/bin/env sh' | '#!/usr/bin/env sh '* | '#!/bin/sh' | '#!/bin/sh '*)
				shell_files+=("$file")
				;;
			esac
		fi
		;;
	esac
done < <(find . -type d \( -name .git -o -name .terraform -o -name node_modules \) -prune -o -type f \( -name '*.tf' -o -name '*.sh' -o -name '*.bash' -o ! -name '*.*' \) -print0)

if [[ "$mode" == --fmt ]]; then
	if [[ ${#tf_dirs[@]} -gt 0 ]] && available terraform; then terraform fmt -recursive; fi
	if [[ ${#shell_files[@]} -gt 0 ]] && available shfmt; then shfmt -w "${shell_files[@]}"; fi
	exit "$missing"
elif [[ "$mode" != check ]]; then
	printf 'Uso: %s [--fmt]\n' "$0" >&2
	exit 2
fi

if [[ ${#tf_dirs[@]} -gt 0 ]]; then
	applicable=1
	if available terraform; then
		terraform fmt -check -recursive
		for dir in "${tf_dirs[@]}"; do
			(cd "$dir" && terraform init -backend=false -input=false && terraform validate -no-color)
			# Offline module tests with mocked providers (no AWS credentials).
			if compgen -G "$dir/tests/*.tftest.hcl" >/dev/null; then
				(cd "$dir" && terraform test -no-color)
			fi
		done
	fi
	if [[ -f .tflint.hcl ]] && available tflint; then
		tflint --init
		tflint --recursive
	fi
	if available trivy; then trivy config --exit-code 1 .; fi
	if available checkov; then checkov -d . --framework terraform; fi
fi
if [[ ${#shell_files[@]} -gt 0 ]]; then
	applicable=1
	if available shellcheck; then shellcheck "${shell_files[@]}"; fi
	if available shfmt; then shfmt -d "${shell_files[@]}"; fi
fi
if [[ -d tests ]]; then
	applicable=1
	if available bats; then
		# node runs the PWA DOM test (tests/static/control_app_dom_test.mjs).
		available node || true
		bats -r tests
		for dir in host/runtimes/*/tests; do
			[[ -d "$dir" ]] || continue
			bats -r "$dir"
		done
	fi
fi
if [[ -f .codex/config.toml ]]; then
	applicable=1
	if available python3 && available codex; then python3 scripts/check-codex.py; fi
fi
# Secret scanning applies to every repository, even before Terraform exists.
if available gitleaks; then gitleaks detect --no-git --redact; fi
if [[ "$applicable" == 0 ]]; then printf 'nada que verificar todavía (sin Terraform, scripts ni tests)\n'; fi
if [[ "$missing" != 0 ]]; then
	printf 'ERROR: faltan herramientas requeridas en modo estricto\n' >&2
	exit 1
fi
printf 'Verificación terminada\n'
