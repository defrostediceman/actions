set shell := ["bash", "-euo", "pipefail", "-c"]

busybox := "docker.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028"
shellcheck := "docker.io/koalaman/shellcheck:v0.11.0@sha256:b9389b73c8f26f710a7171cb7d8848a34a9c1e07a7865e727c9ec4ce99f9a83f"
actionlint := "docker.io/rhysd/actionlint:1.7.8@sha256:2e7e9ce013f9594aa06aaa5194070a6398bd07bd95f78d6ea3cb9bcee36ce90c"

import 'just/shared.just'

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
    podman run --rm --network=none {{ busybox }} true
    [[ "${ACT:-}" == true ]] || grep -q cgroupfs ~/.config/containers/containers.conf
    echo "podman ok"

# Run in CI after ./lint: titles & ranges pass or fail as they should
test-lint:
    #!/usr/bin/env bash
    set -euo pipefail
    lint() { just --justfile just/shared.just lint; }
    # with ! a failure would not stop the script
    rejects() { if lint >/dev/null 2>&1; then echo "test-lint: accepted $1" >&2; exit 1; fi; }
    TITLE="feat(lint): a conventional title & more" lint
    TITLE='Revert "feat(lint): a conventional title"' lint
    TITLE="Not conventional." rejects "a title that is not conventional"
    TITLE="feat: $(printf 'x%.0s' {1..100})" rejects "a title over 100 characters"
    TITLE="feat(lint): this + that" rejects "a + for and"
    TITLE="revert whatever" rejects "a title starting revert"
    TITLE="fixup! feat: x" rejects "a fixup title"
    TITLE="Merge branch x into y" rejects "a merge title"
    FROM=$(git rev-list --max-parents=0 HEAD) TO=HEAD lint
    FROM= TITLE= rejects "neither a title nor a range"
    FROM=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef rejects "a FROM that is no commit"
    FROM=--all rejects "a FROM that is an option"
    FROM=0000000000000000000000000000000000000000 TO=HEAD lint
    echo "test-lint: ok"

# Run in CI: rpm-sign signs a built RPM with a key made for the run, and refuses a key that is not
# the published one's
test-rpm-sign:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(mktemp -d)
    trap 'rm -rf -- "$dir"' EXIT
    mkdir "$dir/rpms" "$dir/other"
    podman run --rm --security-opt label=disable -v "$dir:/out" {{ fedora_image }} bash -euo pipefail -c '
        dnf -q install -y rpm-build sequoia-sq >/dev/null
        printf "%s\n" "Name: rpm-sign-test" "Version: 1" "Release: 1" "Summary: test" "License: MIT" "BuildArch: noarch" \
            "%description" "test" "%files" > /tmp/t.spec
        rpmbuild -bb --define "_rpmdir /tmp/rpms" /tmp/t.spec >/dev/null 2>&1
        cp /tmp/rpms/noarch/*.rpm /out/rpms/
        export HOME=$(mktemp -d)
        sq key generate --batch --own-key --without-password --profile rfc9580 --cipher-suite mldsa65-ed25519 \
            --can-sign --cannot-encrypt --cannot-authenticate --name other --expiration 1d \
            --output /out/other/private --rev-cert "$HOME/rev" 2>/dev/null'
    cp "$dir/rpms/"*.rpm "$dir/other/"
    RPM_SIGN_TEST=1 just --justfile just/shared.just rpm-sign "$dir/rpms"
    # signed again: only the new key's signature is left
    RPM_SIGN_TEST=1 just --justfile just/shared.just rpm-sign "$dir/rpms"
    if GITHUB_REF=refs/tags/v1.0.0 ACT= RPM_SIGN_TEST=1 just --justfile just/shared.just rpm-sign "$dir/rpms" >/dev/null 2>&1; then
        echo "test-rpm-sign: test-signed a release" >&2; exit 1
    fi
    if RPM_SIGNING_KEY=$(<"$dir/other/private") just --justfile just/shared.just rpm-sign "$dir/other" >/dev/null 2>&1; then
        echo "test-rpm-sign: signed with a key that is not the published one" >&2; exit 1
    fi
    if RPM_SIGNING_KEY= just --justfile just/shared.just rpm-sign "$dir/other" >/dev/null 2>&1; then
        echo "test-rpm-sign: signed with no key" >&2; exit 1
    fi
    echo "test-rpm-sign: ok"
