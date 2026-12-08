#!/usr/bin/env bash
set -euo pipefail

[[ "$INPUT_FETCH_DEPTH" =~ ^[0-9]+$ ]] || { echo "::error::fetch-depth must be a number"; exit 1; }
basic=$(printf 'x-access-token:%s' "$INPUT_TOKEN" | base64 -w0)
echo "::add-mask::$basic"
key="http.$GITHUB_SERVER_URL/.extraheader"

cd "$GITHUB_WORKSPACE"
git init -q .
git remote remove origin 2>/dev/null || true
git remote add origin "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY"
git config --local "$key" "AUTHORIZATION: basic $basic"

if [[ "$INPUT_FETCH_DEPTH" == 0 ]]; then
    shallow=()
    [[ "$(git rev-parse --is-shallow-repository)" == false ]] || shallow=(--unshallow)
    git fetch -q --prune --tags "${shallow[@]}" origin '+refs/heads/*:refs/remotes/origin/*'
    git fetch -q origin "$INPUT_REF"
else
    git fetch -q --no-tags --depth="$INPUT_FETCH_DEPTH" origin "$INPUT_REF"
fi
git checkout -q --force --detach FETCH_HEAD

[[ "$INPUT_PERSIST_CREDENTIALS" == true ]] || git config --local --unset-all "$key"
git log -1 --format='checked out %H'
