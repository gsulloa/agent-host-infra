#!/usr/bin/env bash
# Fake pipeline bootstrap: records its environment and links a fake release.
set -euo pipefail
# Signal tests: publish this PID and block until killed.
if [[ -n "${PIPELINE_BOOTSTRAP_BLOCK:-}" ]]; then
	printf '%s\n' "$$" >"$PIPELINE_STATE/bootstrap.pid"
	exec sleep 300
fi
origin=$(git -C "$HOME/.meki-pipeline/repo" config --get remote.origin.url)
jq -cn --arg origin "$origin" --arg remote "${MEKI_PIPELINE_REMOTE-}" --arg proto "${GIT_ALLOW_PROTOCOL-}" \
	--arg ssh "${GIT_SSH_COMMAND-}" --arg gh "${GH_TOKEN-}${GITHUB_TOKEN-}" \
	--arg phome "${MEKI_PIPELINE_HOME-}" --arg cwd "$PWD" --arg uid "$(id -u)" \
	'{tool:"bootstrap",origin:$origin,remote:$remote,protocol:$proto,ssh:$ssh,gh_token:($gh != ""),pipeline_home:$phome,cwd:$cwd,uid:$uid}' >>"$PIPELINE_CALLS"
base="$HOME/.meki-pipeline"
# Record whether this process inherited an open descriptor of the refresh lock.
python3 -I - "$base/.agent-host-refresh.lock" >>"$PIPELINE_CALLS" <<'PY'
import json, os, sys
ino = os.stat(sys.argv[1]).st_ino
leaked = []
for fd in range(3, 64):
    try:
        if os.fstat(fd).st_ino == ino:
            leaked.append(fd)
    except OSError:
        pass
print(json.dumps({'tool': 'lockcheck', 'leaked': leaked}))
PY
mkdir -p "$base/versions/v1.0.0/bin"
: >"$base/versions/v1.0.0/bin/agents-pipeline.mjs"
printf '1.0.0\n' >"$base/versions/v1.0.0/VERSION"
ln -sfn versions/v1.0.0 "$base/current"
if [[ "${PIPELINE_BOOTSTRAP_SSH:-}" == 1 ]]; then
	git -C "$base/repo" remote set-url origin git@github.com:MekiLabs/agents-pipeline.git
fi
exit "${PIPELINE_BOOTSTRAP_RC:-0}"
