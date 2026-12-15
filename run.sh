#!/usr/bin/env bash
set -euo pipefail

# Runs a shared recipe (just/shared.just) from an action of this repository, in the caller's workspace.
# Always with the pinned just of setup-just, never one the job has from elsewhere, which may be too old.
actions=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
just="$RUNNER_TEMP/just/just"
[[ -x "$just" ]] || "$actions/setup-just/setup-just.sh" >/dev/null
exec "$just" --justfile "$actions/just/shared.just" --working-directory "${GITHUB_WORKSPACE:-$PWD}" "$@"
