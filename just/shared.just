# The recipes the actions run in a caller's workspace, each with the pinned just its action installs first, as
# setup-just does: $RUNNER_TEMP/just/just --justfile <the action's copy of this file> --working-directory
# $GITHUB_WORKSPACE <recipe>. Only shared recipes go here: the repository's own dev recipes are in the root
# justfile, which a caller never reaches.
# A recipe that runs another calls {{ just_executable() }} --justfile {{ justfile() }}, never a bare
# `just`, which would find the caller's justfile, or no just at all.

import 'act.just'
import 'bootc.just'
import 'checkout.just'
import 'lint.just'
import 'module.just'
import 'publish.just'
import 'release.just'
import 'rpm.just'
import 'runner.just'

containerfile := source_directory() / "../Containerfile"

# The image of a recipe's tools, built here from Containerfile's STAGE once for each version of that file, and printed
[private]
_tools-image stage:
    #!/usr/bin/env bash
    set -euo pipefail
    repo=localhost/defrostediceman-actions-{{ stage }}
    image=$repo:$(sha256sum < "{{ containerfile }}" | cut -c1-16)
    if ! podman image exists "$image"; then
        context=$(mktemp -d)
        trap 'rm -rf -- "$context"' EXIT
        # not dated by a caller, or it would count as an old one below
        env -u SOURCE_DATE_EPOCH podman build -q --target {{ stage }} -t "$image" -f "{{ containerfile }}" "$context" > /dev/null
        # the images of older versions of Containerfile, unless another run may be using one: only
        # after a week, & without -f, which would take its containers too
        podman images --format '{{{{.Repository}}:{{{{.Tag}}' --filter "reference=$repo" --filter until=168h | grep -vxF "$image" |
            xargs -rn1 podman rmi > /dev/null 2>&1 || true
    fi
    printf '%s\n' "$image"
