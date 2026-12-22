#!/usr/bin/env bash
# Debian package pin rule: no actions at source time. Arguments are data.
# A pin [epoch:]upstream[-revision] is satisfied by the same epoch and upstream
# with an equal or newer packaging revision (Ubuntu security/updates patches).
# Another upstream, older revision or malformed value needs explicit action.
debpin_upstream() {
	local value=$1 epoch=0
	[[ "$value" =~ ^[0-9][A-Za-z0-9.+~:-]*$ ]] || return 1
	if [[ "$value" == *:* ]]; then
		[[ "$value" =~ ^([0-9]{1,4}):(.+)$ ]] || return 1
		epoch=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
	fi
	if [[ "$value" == *-* ]]; then value=${value%-*}; fi
	# After removing the epoch and the revision the upstream must still be non-empty
	# and start with a digit (rejects 1:abc-1 or 1:-1, which pass the first check).
	[[ "$value" =~ ^[0-9][A-Za-z0-9.+~:-]*$ ]] || return 1
	printf '%s:%s\n' "$((10#$epoch))" "$value"
}

debpin_satisfied() {
	local installed=$1 wanted=$2 have want
	have=$(debpin_upstream "$installed") || return 1
	want=$(debpin_upstream "$wanted") || return 1
	[[ "$have" == "$want" ]] || return 1
	[[ "$installed" != "$wanted" ]] || return 0
	dpkg --compare-versions "$installed" ge "$wanted"
}
