#!/usr/bin/env bash
# Fake pipeline bootstrap: records its environment and links a fake release.
set -euo pipefail
origin=$(git -C "$HOME/.meki-pipeline/repo" config --get remote.origin.url)
jq -cn --arg origin "$origin" --arg remote "${MEKI_PIPELINE_REMOTE-}" --arg proto "${GIT_ALLOW_PROTOCOL-}" \
	--arg ssh "${GIT_SSH_COMMAND-}" --arg gh "${GH_TOKEN-}${GITHUB_TOKEN-}" \
	--arg phome "${MEKI_PIPELINE_HOME-}" --arg cwd "$PWD" --arg uid "$(id -u)" \
	'{tool:"bootstrap",origin:$origin,remote:$remote,protocol:$proto,ssh:$ssh,gh_token:($gh != ""),pipeline_home:$phome,cwd:$cwd,uid:$uid}' >>"$PIPELINE_CALLS"
base="$HOME/.meki-pipeline"
mkdir -p "$base/versions/v1.0.0/bin"
: >"$base/versions/v1.0.0/bin/agents-pipeline.mjs"
printf '1.0.0\n' >"$base/versions/v1.0.0/VERSION"
ln -sfn versions/v1.0.0 "$base/current"
if [[ "${PIPELINE_BOOTSTRAP_SSH:-}" == 1 ]]; then
	git -C "$base/repo" remote set-url origin git@github.com:MekiLabs/agents-pipeline.git
fi
exit "${PIPELINE_BOOTSTRAP_RC:-0}"
