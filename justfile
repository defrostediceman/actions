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
    lint() { just --justfile "{{ justfile_directory() }}/just/shared.just" --working-directory "$PWD" lint; }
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
    # shallow clones, from a repository made here: three commits on main, the first not conventional,
    # and a branch off the second
    t=$(mktemp -d)
    trap 'rm -rf -- "$t"' EXIT
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
    git init -q -b main "$t/src"
    for m in "old work" "fix: two" "fix: three"; do git -C "$t/src" commit -q --allow-empty -m "$m"; done
    git -C "$t/src" checkout -q -b pr main~1
    git -C "$t/src" commit -q --allow-empty -m "feat: pr"
    git clone -q --depth 2 --branch main "file://$t/src" "$t/depth2"
    # cut inside the range: the last commit lints, a range back to the start does not
    ( cd "$t/depth2" && FROM=$(git rev-parse HEAD~1) TO=HEAD lint >/dev/null )
    ( cd "$t/depth2" && FROM=0000000000000000000000000000000000000000 TO=HEAD rejects "a range cut off inside" )
    # cut below FROM on a branch that left its line: "old work" would be linted
    git clone -q "file://$t/src" "$t/cut"
    git -C "$t/cut" fetch -q --depth 1 origin main
    ( cd "$t/cut" && FROM=origin/main TO=origin/pr rejects "a range cut off below FROM" )
    # a cut that is not the range's: another repository's commit fetched at depth 1
    git clone -q "file://$t/src" "$t/other"
    git init -q -b main "$t/elsewhere" && git -C "$t/elsewhere" commit -q --allow-empty -m "x" \
        && git -C "$t/elsewhere" commit -q --allow-empty -m "y"
    git -C "$t/other" fetch -q --depth 1 "file://$t/elsewhere" main
    ( cd "$t/other" && FROM=origin/main~1 TO=origin/main lint >/dev/null )
    echo "test-lint: ok"

# A tiny RPM in DIR, for testing rpm-sign
test-rpm-build dir:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "{{ dir }}"
    podman run --rm --security-opt label=disable -v "$(realpath "{{ dir }}"):/out" {{ fedora_image }} bash -euo pipefail -c '
        dnf -q install -y rpm-build >/dev/null
        printf "%s\n" "Name: rpm-sign-test" "Version: 1" "Release: 1" "Summary: test" "License: MIT" "BuildArch: noarch" \
            "%description" "test" "%files" > /tmp/t.spec
        rpmbuild -bb --define "_rpmdir /tmp/rpms" /tmp/t.spec >/dev/null 2>&1
        cp /tmp/rpms/noarch/*.rpm /out/'

# Run in CI: rpm-sign signs a built RPM with a key made for the run, again with only the new key's
# signature left, and refuses test signing on a release tag, a key that is not the published one's
# & no key, each for that reason
test-rpm-sign:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(mktemp -d)
    trap 'rm -rf -- "$dir"' EXIT
    just test-rpm-build "$dir/rpms"
    just test-rpm-build "$dir/other"
    mkdir "$dir/key"
    podman run --rm --security-opt label=disable -v "$dir/key:/out" {{ fedora_image }} bash -euo pipefail -c '
        dnf -q install -y sequoia-sq >/dev/null
        export HOME=$(mktemp -d)
        sq key generate --batch --own-key --without-password --profile rfc9580 --cipher-suite mldsa65-ed25519 \
            --can-sign --cannot-encrypt --cannot-authenticate --name other --expiration 1d \
            --output /out/private --rev-cert "$HOME/rev" 2>/dev/null'
    sign() { just --justfile just/shared.just rpm-sign "$@"; }
    RPM_SIGN_TEST=1 sign "$dir/rpms"
    RPM_SIGN_TEST=1 sign "$dir/rpms"
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then echo "test-rpm-sign: accepted $why" >&2; exit 1; fi
        grep -q "$why" <<<"$out" || { echo "test-rpm-sign: refused, but not for $why: $out" >&2; exit 1; }
    }
    refuses "test signing refused" env GITHUB_REF=refs/tags/v1.0.0 ACT= RPM_SIGN_TEST=1 just --justfile just/shared.just rpm-sign "$dir/rpms"
    refuses "is not the key of" env RPM_SIGNING_KEY="$(<"$dir/key/private")" just --justfile just/shared.just rpm-sign "$dir/other"
    refuses "RPM_SIGNING_KEY is not set" env RPM_SIGNING_KEY= just --justfile just/shared.just rpm-sign "$dir/other"
    echo "test-rpm-sign: ok"

# Run in CI: sysext builds the same image twice from a tree, labels it, builds one from an RPM, and
# refuses what would not merge
test-sysext:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(mktemp -d)
    trap 'rm -rf -- "$dir"' EXIT
    sysext() { env SOURCE_DATE_EPOCH=1700000000 SYSEXT_NAME=sysext-test SYSEXT_VERSION=1.0 "$@" just --justfile just/shared.just sysext "$dir/out"; }
    refuses() {
        local why=$1 out; shift
        if out=$(sysext "$@" 2>&1); then echo "test-sysext: accepted $why" >&2; exit 1; fi
        grep -q "$why" <<<"$out" || { echo "test-sysext: refused, but not for $why: $out" >&2; exit 1; }
    }
    image=$(just --justfile just/shared.just _sysext-image)
    inspect() { podman run --rm --security-opt label=disable -v "$dir/out:/out:ro" "$image" bash -euo pipefail -c "$1"; }

    # from a tree, the same bytes twice, for any architecture or one
    install -D -m 0755 /dev/stdin "$dir/tree/usr/bin/sysext-test-hello" <<< $'#!/bin/sh\necho sysext-test-ok'
    ln "$dir/tree/usr/bin/sysext-test-hello" "$dir/tree/usr/bin/sysext-test-zz-hard"
    ln -s sysext-test-hello "$dir/tree/usr/bin/sysext-test-soft"
    # binary data, which must not be read as entries of the image
    head -c 4000000 /dev/urandom > "$dir/tree/usr/bin/sysext-test-data"
    sysext SYSEXT_TREE="$dir/tree"
    a=$(sha256sum < "$dir/out/sysext-test-1.0.raw")
    sysext SYSEXT_TREE="$dir/tree"
    [[ $(sha256sum < "$dir/out/sysext-test-1.0.raw") == "$a" ]] || { echo "test-sysext: not reproducible" >&2; exit 1; }
    sysext SYSEXT_TREE="$dir/tree" SYSEXT_ARCH=x86-64
    inspect '
        listing=$(unsquashfs -pf /dev/stdout /out/sysext-test-1.0.raw)
        grep -aqx "usr/bin/sysext-test-hello x security.selinux=system_u:object_r:bin_t:s0" <<<"$listing"
        grep -aqx "usr/bin/sysext-test-zz-hard L usr/bin/sysext-test-hello" <<<"$listing"
        grep -aqx "usr/lib/extension-release.d/extension-release.sysext-test x user.extension-release.strict=false" <<<"$listing"
        [[ $(unsquashfs -cat /out/sysext-test-1.0.raw usr/lib/extension-release.d/extension-release.sysext-test) == $'\''ID=_any\nSYSEXT_SCOPE=system'\'' ]]
        [[ $(unsquashfs -cat /out/sysext-test-1.0-x86-64.raw usr/lib/extension-release.d/extension-release.sysext-test) == $'\''ID=_any\nARCHITECTURE=x86-64\nSYSEXT_SCOPE=system'\'' ]]'

    # from an RPM, for one Fedora release
    mkdir "$dir/rpms" "$dir/sgid"
    podman run --rm --security-opt label=disable -v "$dir/rpms:/out" -v "$dir/sgid:/sgid" {{ fedora_image }} bash -euo pipefail -c '
        dnf -q install -y rpm-build >/dev/null
        printf "%s\n" "Name: sysext-test" "Version: 1" "Release: 1" "Summary: test" "License: MIT" "BuildArch: noarch" \
            "%description" "test" "%install" "install -D -m 0644 /dev/null %{buildroot}/usr/share/sysext-test/data" \
            "%files" "/usr/share/sysext-test/data" > /tmp/t.spec
        rpmbuild -bb --define "_rpmdir /tmp/rpms" /tmp/t.spec >/dev/null 2>&1
        cp /tmp/rpms/noarch/*.rpm /out/
        # a setgid file of the tty group, which an image owned by root would make setgid root
        printf "%s\n" "Name: sysext-sgid" "Version: 1" "Release: 1" "Summary: test" "License: MIT" "BuildArch: noarch" \
            "%description" "test" "%install" "install -D -m 0755 /dev/null %{buildroot}/usr/bin/sysext-sgid" \
            "%files" "%attr(2755,root,tty) /usr/bin/sysext-sgid" > /tmp/s.spec
        rpmbuild -bb --define "_rpmdir /tmp/sgid" /tmp/s.spec >/dev/null 2>&1
        cp /tmp/sgid/noarch/*.rpm /sgid/'
    rm -f "$dir/out/sysext-test-1.0.raw"
    sysext SYSEXT_RPMS="$dir/rpms" SYSEXT_ID=fedora SYSEXT_VERSION_ID=45
    inspect '
        listing=$(unsquashfs -pf /dev/stdout /out/sysext-test-1.0.raw)
        grep -aq "^usr/share/sysext-test/data R " <<<"$listing"
        [[ $(unsquashfs -cat /out/sysext-test-1.0.raw usr/lib/extension-release.d/extension-release.sysext-test) == $'\''ID=fedora\nVERSION_ID=45\nSYSEXT_SCOPE=system'\'' ]]'

    # what would not merge, or merge nowhere
    just test-rpm-build "$dir/empty"
    refuses "neither /usr nor /opt" SYSEXT_RPMS="$dir/empty"
    install -D -m 0644 /dev/null "$dir/etc-tree/etc/sysext-test.conf"
    install -D -m 0644 /dev/null "$dir/etc-tree/usr/share/sysext-test/x"
    refuses "only /usr and /opt merge" SYSEXT_TREE="$dir/etc-tree"
    install -D -m 0644 /dev/null "$dir/own/usr/lib/extension-release.d/extension-release.sysext-test"
    refuses "the builder writes it" SYSEXT_TREE="$dir/own"
    refuses "needs SYSEXT_VERSION_ID" SYSEXT_TREE="$dir/tree" SYSEXT_ID=fedora
    refuses "not both or neither" SYSEXT_TREE="$dir/tree" SYSEXT_RPMS="$dir/rpms"
    refuses "not both or neither"
    refuses "SYSEXT_NAME must be" SYSEXT_TREE="$dir/tree" SYSEXT_NAME=../x
    refuses "SYSEXT_ARCH is" SYSEXT_TREE="$dir/tree" SYSEXT_ARCH=amd64
    install -D -m 0644 /dev/null "$dir/osr/usr/lib/os-release"
    refuses "would replace the host" SYSEXT_TREE="$dir/osr"
    install -D -m 0644 /dev/null "$dir/space/usr/share/a b"
    refuses "paths with spaces" SYSEXT_TREE="$dir/space"
    refuses "would become root" SYSEXT_RPMS="$dir/sgid"
    mkdir -p "$dir/dup/a" "$dir/dup/b"
    cp "$dir/rpms/"*.rpm "$dir/dup/a/"; cp "$dir/rpms/"*.rpm "$dir/dup/b/"
    refuses "two RPMs named" SYSEXT_RPMS="$dir/dup/a $dir/dup/b"
    echo "test-sysext: ok"

# CI runners only: merges the image the sysext action built into this host's /usr, runs its
# program from there, and unmerges it
test-sysext-merge image:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ "${CI:-}" == true && "${ACT:-}" != true ]] || { echo "test-sysext-merge changes /usr: GitHub's runners only" >&2; exit 1; }
    [[ ! -e /usr/bin/sysext-test-hello ]] || { echo "test-sysext-merge: /usr/bin/sysext-test-hello is there already" >&2; exit 1; }
    # under its own name, NAME-VERSION.raw, as a host gets it
    target=/run/extensions/$(basename "{{ image }}")
    sudo install -D -m 0644 "{{ image }}" "$target"
    trap 'sudo systemd-sysext unmerge || true; sudo rm -f "$target"' EXIT
    sudo systemd-sysext refresh
    systemd-sysext status
    [[ $(/usr/bin/sysext-test-hello) == sysext-test-ok ]]
    echo "test-sysext-merge: ok"
