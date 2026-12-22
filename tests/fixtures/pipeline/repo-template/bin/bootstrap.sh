#!/usr/bin/env bash
# Fake pipeline bootstrap: records its environment and links a fake release.
# The variable names and the default directory come from the test, which reads
# them from host/core/lib/pipeline.sh.
set -euo pipefail
home_var=${PIPELINE_ENV_HOME:?} remote_var=${PIPELINE_ENV_REMOTE:?}
base=${!home_var:-$HOME/${PIPELINE_HOME_DIRNAME:?}}
# Signal tests: publish this PID and block until killed. "ignore-term" mimics a
# step that only stops at timeout's KILL; ignore TERM before publishing the PID.
if [[ -n "${PIPELINE_BOOTSTRAP_BLOCK:-}" ]]; then
	if [[ "$PIPELINE_BOOTSTRAP_BLOCK" == ignore-term ]]; then trap '' TERM; fi
	printf '%s\n' "$$" >"$PIPELINE_STATE/bootstrap.pid"
	exec sleep 300
fi
origin=$(git -C "$base/repo" config --get remote.origin.url)
jq -cn --arg origin "$origin" --arg remote "${!remote_var-}" --arg proto "${GIT_ALLOW_PROTOCOL-}" \
	--arg ssh "${GIT_SSH_COMMAND-}" --arg gh "${GH_TOKEN-}${GITHUB_TOKEN-}" \
	--arg phome "${!home_var-}" --arg cwd "$PWD" --arg uid "$(id -u)" \
	'{tool:"bootstrap",origin:$origin,remote:$remote,protocol:$proto,ssh:$ssh,gh_token:($gh != ""),pipeline_home:$phome,cwd:$cwd,uid:$uid}' >>"$PIPELINE_CALLS"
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
	git -C "$base/repo" remote set-url origin git@github.com:example/agents-pipeline.git
fi
exit "${PIPELINE_BOOTSTRAP_RC:-0}"
