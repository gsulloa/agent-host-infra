#!/usr/bin/env bash
# Compare the installed gate tools with the GATE_*_VERSION pins of
# host/versions.env. STRICT=1 fails on any missing or different tool; otherwise
# the differences are only warnings. Run from the repository root.
#
# GATE_VERSIONS_FILE overrides the pins file (tests).
set -euo pipefail

versions_file=${GATE_VERSIONS_FILE:-host/versions.env}
strict=${STRICT:-0}
problems=0

pinned() {
	local line
	line=$(grep -m1 "^GATE_$1_VERSION=" "$versions_file" 2>/dev/null || true)
	printf '%s' "${line#*=}"
}

# Print the installed version of $1, or nothing when it is absent or unreadable.
installed() {
	case "$1" in
	terraform) terraform version 2>/dev/null | sed -n '1s/^Terraform v//p' ;;
	tflint) tflint --version 2>/dev/null | sed -n '1s/^TFLint version //p' ;;
	trivy) trivy --version 2>/dev/null | sed -n '1s/^Version: //p' ;;
	checkov) checkov --version 2>/dev/null | sed -n '1p' ;;
	shellcheck) shellcheck --version 2>/dev/null | sed -n 's/^version: //p' ;;
	shfmt) shfmt --version 2>/dev/null | sed -n '1s/^v//;1p' ;;
	gitleaks) gitleaks version 2>/dev/null | sed -n '1s/^v//;1p' ;;
	bats) bats --version 2>/dev/null | sed -n '1s/^Bats //p' ;;
	esac
}

report() {
	local level=AVISO
	[[ "$strict" != 1 ]] || level=ERROR
	printf '%s: %s\n' "$level" "$*" >&2
	problems=1
}

if [[ ! -r "$versions_file" ]]; then
	report "no se puede leer ${versions_file}"
else
	for tool in terraform tflint trivy checkov shellcheck shfmt gitleaks bats; do
		want=$(pinned "$(printf '%s' "$tool" | tr '[:lower:]' '[:upper:]')")
		if [[ -z "$want" ]]; then
			report "${tool}: sin versión fijada en ${versions_file}"
			continue
		fi
		have=$(command -v "$tool" >/dev/null 2>&1 && installed "$tool" || true)
		if [[ -z "$have" ]]; then
			report "${tool} encontrada ausente, fijada ${want}"
		elif [[ "$have" != "$want" ]]; then
			report "${tool} encontrada ${have}, fijada ${want}"
		fi
	done
	if [[ -f .terraform-version ]]; then
		tf_file=$(tr -d '[:space:]' <.terraform-version)
		tf_pin=$(pinned TERRAFORM)
		if [[ "$tf_file" != "$tf_pin" ]]; then
			report ".terraform-version (${tf_file}) difiere de GATE_TERRAFORM_VERSION (${tf_pin})"
		fi
	fi
fi

if [[ "$problems" != 0 ]]; then
	printf 'Instale las versiones fijadas con "make gate-tools" (en el host: "make provision").\n' >&2
	[[ "$strict" != 1 ]] || exit 1
fi
exit 0
