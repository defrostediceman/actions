#!/usr/bin/env bash
set -euo pipefail

# Runs a recipe of this repository's justfile, from an action of it, in the caller's workspace.
# Installs just first if the job has none.
actions=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
just=just
if ! command -v just >/dev/null; then
    "$actions/setup-just/setup-just.sh" >/dev/null
    just="$RUNNER_TEMP/just/just"
fi
exec "$just" --justfile "$actions/justfile" --working-directory "${GITHUB_WORKSPACE:-$PWD}" "$@"
