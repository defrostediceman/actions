set shell := ["bash", "-euo", "pipefail", "-c"]

shellcheck := "docker.io/koalaman/shellcheck:v0.11.0@sha256:b9389b73c8f26f710a7171cb7d8848a34a9c1e07a7865e727c9ec4ce99f9a83f"
actionlint := "docker.io/rhysd/actionlint:1.7.8@sha256:2e7e9ce013f9594aa06aaa5194070a6398bd07bd95f78d6ea3cb9bcee36ce90c"

import 'just/runner.just'

[private]
default:
    @just --list

ci: shellcheck actionlint

shellcheck:
    podman run --rm -v "{{ justfile_directory() }}:/src:ro,z" -w /src {{ shellcheck }} $(git ls-files '*.sh')
actionlint:
    podman run --rm -v "{{ justfile_directory() }}:/src:ro,z" -w /src {{ actionlint }}

# Run in CI after ./checkout: the token is on disk only when kept, and then works.
test-checkout persist:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ "{{ persist }}" == true ]]; then
        git config --local --get-regexp extraheader >/dev/null
        git ls-remote -q origin HEAD >/dev/null
    else
        ! git config --local --get-regexp extraheader
    fi
    [[ -z "$(git status --porcelain --ignored)" ]]
    git rev-parse --verify -q origin/main >/dev/null
    echo "checkout ok (persist={{ persist }})"

# Run in CI after ./setup-podman: rootless podman runs a container
test-podman:
    podman run --rm --network=none {{ shellcheck }} --version >/dev/null
    grep -q cgroupfs ~/.config/containers/containers.conf
    echo "podman ok"
