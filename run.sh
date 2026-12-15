#!/usr/bin/env bash
set -euo pipefail

# Runs a shared recipe (just/shared.just) from an action of this repository, in the caller's workspace.
# Installs just first if the job has none.
actions=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
just=just
if ! command -v just >/dev/null; then
    "$actions/setup-just/setup-just.sh" >/dev/null
    just="$RUNNER_TEMP/just/just"
fi
exec "$just" --justfile "$actions/just/shared.just" --working-directory "${GITHUB_WORKSPACE:-$PWD}" "$@"
