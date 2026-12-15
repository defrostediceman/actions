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

# GitHub's runners only: merges the image the sysext action built into this host's /usr, runs its
# program from there, and unmerges it
test-sysext-merge image:
    #!/usr/bin/env bash
    set -euo pipefail
    # not CI, which is easily set by hand on a host whose /usr this would change
    [[ "${RUNNER_ENVIRONMENT:-}" == github-hosted && "${ACT:-}" != true ]] || { echo "test-sysext-merge changes /usr: GitHub's runners only" >&2; exit 1; }
    [[ ! -e /usr/bin/sysext-test-hello ]] || { echo "test-sysext-merge: /usr/bin/sysext-test-hello is there already" >&2; exit 1; }
    # under its own name, NAME-VERSION.raw, as a host gets it
    target=/run/extensions/$(basename "{{ image }}")
    sudo install -D -m 0644 "{{ image }}" "$target"
    trap 'sudo systemd-sysext unmerge || true; sudo rm -f "$target"' EXIT
    sudo systemd-sysext refresh
    systemd-sysext status
    [[ $(/usr/bin/sysext-test-hello) == sysext-test-ok ]]
    echo "test-sysext-merge: ok"

# Run in CI: the next version from the commits, a tag made & its workflow started once, and a tag
# verified, against a stand-in for gh
test-release-tag:
    #!/usr/bin/env bash
    set -euo pipefail
    t=$(mktemp -d)
    trap 'rm -rf -- "$t"' EXIT
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
    unset FLOOR WORKFLOW ACT GITHUB_OUTPUT
    shared() { {{ quote(just_executable()) }} --justfile {{ quote(justfile_directory() / "just/shared.just") }} --working-directory "$t/repo" "$@"; }
    die() { echo "test-release-tag: $1" >&2; exit 1; }
    is() { [[ "$2" == "$3" ]] || die "$1: '$2', not '$3'"; }
    commit() { git -C "$t/repo" commit -q --allow-empty -m "$1"; }
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then die "accepted: $why"; fi
        grep -qF -- "$why" <<<"$out" || die "refused, but not for '$why': $out"
    }
    # the version after a release at $1 & the messages after it
    next() {
        local from=$1; shift
        rm -rf "$t/repo"; git init -q -b main "$t/repo"
        mkdir -p "$t/repo/.github/workflows"; touch "$t/repo/.github/workflows/release.yaml"
        git -C "$t/repo" add .github; commit "feat: start"
        [[ -z "$from" ]] || git -C "$t/repo" tag -a -m "$from" "$from"
        for m in "$@"; do commit "$m"; done
        shared release-next
    }
    is "a fix" "$(next v1.2.3 'fix: a' 'docs: b')" v1.2.4
    is "a feature" "$(next v1.2.3 'feat(x): a' 'fix: b')" v1.3.0
    is "a breaking change" "$(next v1.2.3 'fix!: a' 'feat: b')" v2.0.0
    is "a breaking footer" "$(next v1.2.3 $'fix: a\n\nBREAKING CHANGE: b')" v2.0.0
    is "a breaking change before 1.0" "$(next v0.2.3 'feat!: a')" v0.3.0
    is "a breaking footer, hyphened" "$(next v1.2.3 $'fix: a\n\nBREAKING-CHANGE: b')" v2.0.0
    is "a performance change" "$(next v1.2.3 'perf: a')" v1.2.4
    is "a revert" "$(next v1.2.3 'revert: a')" v1.2.4
    is "a revert button" "$(next v1.2.3 'Revert "feat: a"')" v1.2.4
    is "nothing to release" "$(next v1.2.3 'ci: a' 'chore: b' 'not conventional')" ""
    is "no commits" "$(next v1.2.3)" ""
    is "a prerelease is not counted from" "$(next v1.2.3 'feat: a'; git -C "$t/repo" tag -a -m x v1.3.0-rc.1; commit 'fix: b'; shared release-next)" $'v1.3.0\nv1.3.0'
    refuses "for a first release, give a floor" next ""
    is "a first release" "$(FLOOR=v0.0.0 next "")" v0.1.0
    is "a floor above the last release" "$(FLOOR=v2.0.0 next v1.2.3 'fix: a')" v2.0.1
    is "a floor below it" "$(FLOOR=v1.0.0 next v1.2.3 'fix: a')" v1.2.4
    is "a floor below it, by version" "$(FLOOR=v1.9.0 next v1.10.0 'fix: a')" v1.10.1
    next v1.3.0 'feat: a' >/dev/null
    git -C "$t/repo" checkout -q -b hotfix HEAD~1; commit 'fix: b'; git -C "$t/repo" tag -a -m v1.2.4 v1.2.4
    git -C "$t/repo" checkout -q main; git -C "$t/repo" merge -q --no-edit hotfix
    is "a lower release merged in" "$(shared release-next)" v1.4.0
    next v1.2.3 'fix: a' 'fix: b' >/dev/null
    rm -f "$t/repo/.git/objects/$(git -C "$t/repo" rev-parse HEAD~1 | sed 's|^..|&/|')"
    if shared release-next >/dev/null 2>&1; then die "a broken history was read as nothing to release"; fi
    refuses "is not vMAJOR.MINOR.PATCH" env FLOOR=1.0 {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-next
    next v1.2.3 'fix: a' 'fix: b' >/dev/null
    git clone -q --depth 1 "file://$t/repo" "$t/shallow"
    refuses "the history is cut off" {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/shallow" release-next
    for tag in v1.2.3 v1.2.3-rc.1 v0.0.0-x-y.0; do shared release-check-tag "$tag"; done
    for tag in 1.2.3 v1.2 v01.2.3 v1.2.3-01 v1.2.3- 'v1.2.3+b' 'v1.2.3;id'; do refuses "is not vMAJOR.MINOR.PATCH" shared release-check-tag "$tag"; done

    # gh, as far as these recipes use it: it keeps what it is asked, & makes the tag in the repository
    mkdir "$t/bin"
    cat > "$t/bin/gh" <<'SH'
    #!/usr/bin/env bash
    set -euo pipefail
    printf '%s\n' "$*" >> "$FAKE/calls"
    arg() { local a; for a in "$@"; do [[ "$a" != "$key="* ]] || printf %s "${a#"$key="}"; done; }
    case "$1 $2" in
        *) [[ ! -e "$FAKE/down" ]] || { echo "HTTP 502" >&2; exit 1; } ;;&
        "api repos/o/r/git/tags")
            key=tag; tag=$(arg "$@"); key=object; commit=$(arg "$@")
            printf 'object %s\ntype commit\ntag %s\ntagger t <t@example.invalid> 0 +0000\n\n%s\n' "$commit" "$tag" "$tag" \
                | git -C "$FAKE/repo" mktag ;;
        "api repos/o/r/git/refs")
            key=ref; ref=$(arg "$@"); key=sha; git -C "$FAKE/repo" update-ref "$ref" "$(arg "$@")" "" ;;
        "api repos/o/r/git/ref/tags/"*)
            o=$(git -C "$FAKE/repo" rev-parse "refs/tags/${2##*/}")
            [[ "$(git -C "$FAKE/repo" cat-file -t "$o")" != tag ]] || echo "$o" ;;
        "api repos/o/r/git/tags/"*)
            git -C "$FAKE/repo" cat-file tag "${2##*/}" \
                | jq -Rn '[inputs | split(" ")] | {tag: .[2][1], object: {type: .[1][1], sha: .[0][1]}}' ;;
        "release view")
            if grep -qxF "$3" "$FAKE/released"; then echo false; elif grep -qsxF "$3" "$FAKE/drafts"; then echo true
            else echo "release not found" >&2; exit 1; fi ;;
        # runs: of v1.3.0, whatever was set; of any other branch, one in progress
        "run list")
            [[ "$*" == *"--workflow release.yaml --branch v1.3.0 --json status --jq "* ]] || { echo 9; exit; }
            jq "${@: -1}" "$FAKE/runs" ;;
        "workflow run") ;;
        *) echo "gh: unexpected: $*" >&2; exit 1 ;;
    esac
    SH
    chmod +x "$t/bin/gh"
    export PATH="$t/bin:$PATH" FAKE=$t GITHUB_REPOSITORY=o/r GITHUB_OUTPUT=$t/output
    echo '[{"status":"completed"}]' > "$t/runs"; echo v1.2.3 > "$t/released"
    started() { grep -c '^workflow run' "$t/calls" || true; }
    tag() {
        : > "$t/calls"; : > "$t/output"
        git -C "$t/repo" update-ref refs/remotes/origin/main main
        GITHUB_REF=refs/heads/main GITHUB_SHA=$(git -C "$t/repo" rev-parse HEAD) WORKFLOW=${1-release.yaml} shared release-tag
    }
    next v1.2.3 'feat: a' >/dev/null
    tag; is "a new tag" "$(< "$t/output")" tag=v1.3.0
    is "its type" "$(git -C "$t/repo" cat-file -t v1.3.0)" tag
    is "its commit" "$(git -C "$t/repo" rev-parse 'v1.3.0^{commit}')" "$(git -C "$t/repo" rev-parse HEAD)"
    grep -qx 'workflow run release.yaml --repo o/r --ref v1.3.0' "$t/calls" || die "the release was not started"
    tag; is "run again, with no release: started" "$(started)" 1
    echo '[{"status":"completed"},{"status":"queued"}]' > "$t/runs"; tag; is "run again, while it is released: started" "$(started)" 0
    echo '[]' > "$t/runs"; echo v1.3.0 > "$t/released"; tag; is "run again, released: started" "$(started)" 0
    : > "$t/released"; echo v1.3.0 > "$t/drafts"; tag; is "run again, a draft left: started" "$(started)" 1
    rm "$t/drafts"; touch "$t/down"; refuses "looking for the release of v1.3.0: HTTP 502" tag
    is "run again, GitHub failing: started" "$(started)" 0
    rm "$t/down"
    for other in v2 v1.2.9 v1.4.0-rc.1; do git -C "$t/repo" tag -a -m x "$other"; done
    tag; is "several tags here: the highest final release" "$(< "$t/output")" tag=v1.3.0
    git -C "$t/repo" tag -d v2 v1.2.9 v1.4.0-rc.1 >/dev/null
    tag ""; is "a tag here, only tagging" "$(< "$t/output") $(< "$t/calls")" "tag=v1.3.0 "
    commit 'docs: b'; tag; is "nothing to release: output" "$(< "$t/output")" ""
    is "nothing to release: calls" "$(< "$t/calls")" ""
    commit 'fix: b'; commit 'fix: c'; tag ""; is "only tagged" "$(< "$t/output")" tag=v1.3.1
    is "only tagged: started" "$(started)" 0
    git -C "$t/repo" checkout -q --detach HEAD~1; tag; is "an older push run again: calls" "$(< "$t/calls")" ""
    is "an older push run again: output" "$(< "$t/output")" ""
    git -C "$t/repo" checkout -q main
    commit 'fix: d'
    # a higher release on a branch that is not main's counts for nothing
    git -C "$t/repo" checkout -q -b other; commit 'feat: e'; git -C "$t/repo" tag -a -m v5.0.0 v5.0.0
    git -C "$t/repo" checkout -q main; tag ""; is "a release on another branch" "$(< "$t/output")" tag=v1.3.2
    git -C "$t/repo" tag -d v5.0.0 v1.3.2 >/dev/null
    refuses "only main is released" env GITHUB_REF=refs/heads/x GITHUB_SHA=x {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-tag
    refuses "is checked out, not the" env GITHUB_REF=refs/heads/main GITHUB_SHA=x {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-tag
    refuses "there is no .github/workflows/release.yml here" env GITHUB_REF=refs/heads/main WORKFLOW=release.yml {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-tag
    refuses "is no workflow file's name" env WORKFLOW=--repo=x {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-tag
    : > "$t/calls"; ACT=true shared release-tag | grep -qx 'release-tag: under act: would release v1.3.2' || die "under act"
    is "under act: calls" "$(< "$t/calls")" ""

    git -C "$t/repo" update-ref refs/remotes/origin/main main
    verify() { GITHUB_REF=refs/$1 GITHUB_SHA=$(git -C "$t/repo" rev-parse "${2:-$1}^{commit}") shared verify-tag; }
    : > "$t/output"; verify tags/v1.3.0
    is "a verified tag" "$(< "$t/output")" "tag=v1.3.0"$'\n'"commit=$(git -C "$t/repo" rev-parse 'v1.3.0^{commit}')"
    refuses "not on a tag" verify heads/main
    refuses "does not name" verify tags/v1.3.0 heads/main
    touch "$t/down"; refuses "HTTP 502" verify tags/v1.3.0; rm "$t/down"
    git -C "$t/repo" update-ref refs/tags/v1.5.0 "$(git -C "$t/repo" rev-parse refs/tags/v1.3.0)"
    refuses "does not name" verify tags/v1.5.0
    git -C "$t/repo" tag -a -m v1.6.0 v1.6.0 'HEAD^{tree}'
    refuses "does not name" env GITHUB_REF=refs/tags/v1.6.0 GITHUB_SHA="$(git -C "$t/repo" rev-parse 'HEAD^{tree}')" \
        {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" verify-tag
    git -C "$t/repo" tag v1.4.0; refuses "is not an annotated tag" verify tags/v1.4.0
    git -C "$t/repo" tag -a -m x vnext; refuses "is not vMAJOR.MINOR.PATCH" verify tags/vnext
    git -C "$t/repo" checkout -q -b side; commit 'feat: e'; git -C "$t/repo" tag -a -m v2.0.0 v2.0.0
    refuses "is not on main" verify tags/v2.0.0
    # a tag named as the branch is found before it
    git -C "$t/repo" tag -a -m x origin/main
    refuses "is not on main" verify tags/v2.0.0
    git -C "$t/repo" tag -d origin/main >/dev/null
    git -C "$t/repo" update-ref -d refs/remotes/origin/main; refuses "fetch-depth 0" verify tags/v1.3.0
    echo "test-release-tag: ok"

# Run in CI: a release's files are handed on, summed, signed with a key made for the run, drafted &
# published against a stand-in for gh, and what is not a release's is refused
test-release-files:
    #!/usr/bin/env bash
    set -euo pipefail
    t=$(mktemp -d)
    trap 'rm -rf -- "$t"' EXIT
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
    unset ACT GITHUB_REF GITHUB_REF_NAME PROVENANCE SUMS WORKFLOW_REF RELEASE_SIGN_TEST RELEASE_UNSIGNED
    export GITHUB_REPOSITORY=o/r GITHUB_OUTPUT=$t/output
    just=({{ quote(just_executable()) }} --justfile {{ quote(justfile_directory() / "just/shared.just") }} --working-directory "$t/repo")
    shared() { "${just[@]}" "$@"; }
    die() { echo "test-release-files: $1" >&2; exit 1; }
    is() { [[ "$2" == "$3" ]] || die "$1: '$2', not '$3'"; }
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then die "accepted: $why"; fi
        grep -qF -- "$why" <<<"$out" || die "refused, but not for '$why': $out"
    }
    git init -q -b main "$t/repo"
    commit() { git -C "$t/repo" commit -q --allow-empty -m "$1"; }
    tag() { git -C "$t/repo" tag -a -m "$1" "$1"; }

    # handed from the build to the signing job
    fresh() { rm -rf "$t/d"; mkdir "$t/d"; echo one > "$t/d/tool-linux-amd64"; echo two > "$t/d/tool-1.0~rc.1-1.x86_64.rpm"; }
    fresh; : > "$t/output"; shared release-hash "$t/d" >/dev/null
    sums=$(sed '1d;$d' "$t/output"); is "sums" "$(wc -l <<<"$sums")" 2
    SUMS=$sums shared release-recheck "$t/d"
    echo x >> "$t/d/tool-linux-amd64"; refuses "changed since the build" env SUMS="$sums" "${just[@]}" release-recheck "$t/d"
    fresh; touch "$t/d/more"; refuses "does not hold the files that were built" env SUMS="$sums" "${just[@]}" release-recheck "$t/d"
    fresh; rm "$t/d/tool-linux-amd64"; refuses "does not hold the files that were built" env SUMS="$sums" "${just[@]}" release-recheck "$t/d"
    refuses "SUMS is not set" env SUMS= "${just[@]}" release-recheck "$t/d"
    fresh; ln -s /etc/passwd "$t/d/link"; refuses "no plain file" shared release-hash "$t/d"
    fresh; mkdir "$t/d/sub"; refuses "no plain file" shared release-hash "$t/d"
    for name in "a b" "-rf" $'a\nb' '$(id)' .hidden; do fresh; touch -- "$t/d/$name"; refuses "no plain file" shared release-hash "$t/d"; done
    for name in SHA256SUMS x.sigstore.json; do fresh; touch "$t/d/$name"; refuses "signing writes these" shared release-hash "$t/d"; done
    rm -rf "$t/d"; mkdir "$t/d"; refuses "is empty" shared release-hash "$t/d"

    # signed
    test=(env RELEASE_SIGN_TEST=1 "${just[@]}")
    fresh; refuses "no SHA256SUMS" "${test[@]}" release-sign "$t/d"
    shared release-sums "$t/d" >/dev/null; refuses "there already" shared release-sums "$t/d"
    refuses "test signing refused" env GITHUB_REF=refs/tags/v1.0.0 "${test[@]}" release-sign "$t/d"
    refuses "not on a tag" env GITHUB_REF=refs/heads/main "${just[@]}" release-sign "$t/d"
    refuses "WORKFLOW_REF is not set" env GITHUB_REF=refs/tags/v1.0.0 "${just[@]}" release-sign "$t/d"
    refuses "PROVENANCE names no bundle" env GITHUB_REF=refs/tags/v1.0.0 WORKFLOW_REF=x "${just[@]}" release-sign "$t/d"
    refuses "not exactly a release's files" shared release-files "$t/d"
    RELEASE_UNSIGNED=1 shared release-files "$t/d"
    "${test[@]}" release-sign "$t/d"
    is "signatures" "$(cd "$t/d" && echo *.sigstore.json)" "SHA256SUMS.sigstore.json tool-1.0~rc.1-1.x86_64.rpm.sigstore.json tool-linux-amd64.sigstore.json"
    refuses "signed already" "${test[@]}" release-sign "$t/d"
    "${test[@]}" release-files "$t/d"
    refuses "not exactly a release's files" shared release-files "$t/d"
    refuses "not exactly a release's files" env RELEASE_UNSIGNED=1 "${just[@]}" release-files "$t/d"
    echo '{}' > "$t/d/r-v1.1.0-provenance.sigstore.json"; shared release-files "$t/d"
    touch "$t/d/more"; refuses "not exactly a release's files" shared release-files "$t/d"; rm "$t/d/more"
    cp -r "$t/d" "$t/changed"; echo x >> "$t/changed/tool-linux-amd64"; refuses "FAILED" shared release-files "$t/changed"

    # the notes: titles only, since the last final release
    commit "feat: one"; tag v1.0.0; commit "feat: two"; tag v1.1.0-rc.1; commit $'fix: three\n\nbody'; tag v1.1.0
    is "notes" "$(shared release-notes v1.1.0)" $'* fix: three\n* feat: two\n\n**Full changelog**: https://github.com/o/r/compare/v1.0.0...v1.1.0'
    is "the first release's notes" "$(shared release-notes v1.0.0)" "* feat: one"
    refuses "no tag v9.0.0 here" shared release-notes v9.0.0

    # drafted & published
    mkdir "$t/bin"
    cat > "$t/bin/gh" <<'SH'
    #!/usr/bin/env bash
    set -euo pipefail
    [[ ! -e "$FAKE/down" ]] || { echo "HTTP 502" >&2; exit 1; }
    case "$1 $2" in
        "api repos/o/r/commits/"*) cat "$FAKE/commit" ;;
        "release view") [[ -e "$FAKE/draft" ]] || { echo "release not found" >&2; exit 1; }; cat "$FAKE/draft" ;;
        "release list") cat "$FAKE/released" ;;
        "release create"|"release delete"|"release edit") printf '%s\n' "${*/#$FAKE\//}" >> "$FAKE/calls" ;;
        *) echo "gh: unexpected: $*" >&2; exit 1 ;;
    esac
    SH
    chmod +x "$t/bin/gh"
    export PATH="$t/bin:$PATH" FAKE=$t
    GITHUB_SHA=$(git -C "$t/repo" rev-parse HEAD); export GITHUB_SHA
    echo "$GITHUB_SHA" > "$t/commit"; : > "$t/calls"
    on() { local ref=$1; shift; env GITHUB_REF="refs/$ref" "${just[@]}" "$@"; }
    refuses "not on a tag" on heads/main release-draft "$t/d"
    on tags/v1.1.0 release-draft "$t/d"
    grep -q '^release create v1.1.0 --repo o/r --draft --verify-tag --title v1.1.0 --notes-file ' "$t/calls" || die "no draft: $(< "$t/calls")"
    is "files given" "$(grep -o "$t/d/[^ ]*\|d/[^ ]*" "$t/calls" | sort -u | wc -l)" 7
    if grep -q -- --prerelease "$t/calls"; then die "a final release drafted as a prerelease"; fi
    : > "$t/calls"; echo true > "$t/draft"; on tags/v1.1.0 release-draft "$t/d"
    is "a draft left is replaced" "$(cut -d' ' -f1-3 "$t/calls")" $'release delete v1.1.0\nrelease create v1.1.0'
    : > "$t/calls"; echo false > "$t/draft"; refuses "is published already" on tags/v1.1.0 release-draft "$t/d"
    touch "$t/down"; refuses "HTTP 502" on tags/v1.1.0 release-draft "$t/d"; rm "$t/down" "$t/draft"
    echo 0000 > "$t/commit"; refuses "now names 0000" on tags/v1.1.0 release-draft "$t/d"
    echo true > "$t/draft"; refuses "now names 0000" on tags/v1.1.0 release-promote
    is "refused: calls" "$(< "$t/calls")" ""
    echo "$GITHUB_SHA" > "$t/commit"
    rm "$t/draft"; on tags/v1.1.0-rc.1 release-draft "$t/d"; grep -q -- ' --prerelease ' "$t/calls" || die "a prerelease is not marked so"
    echo true > "$t/draft"
    promote() { : > "$t/calls"; printf '%s\n' "${@:2}" > "$t/released"; on "tags/$1" release-promote >/dev/null; cat "$t/calls"; }
    is "the highest" "$(promote v1.10.0 v1.9.0)" "release edit v1.10.0 --repo o/r --draft=false --latest=true"
    is "the first" "$(promote v1.0.0)" "release edit v1.0.0 --repo o/r --draft=false --latest=true"
    is "an older line" "$(promote v1.0.1 v1.10.0 v1.2.0)" "release edit v1.0.1 --repo o/r --draft=false --latest=false"
    is "a prerelease" "$(promote v2.0.0-rc.1 v1.10.0)" "release edit v2.0.0-rc.1 --repo o/r --draft=false --latest=false"
    echo false > "$t/draft"; is "published already" "$(promote v1.10.0)" ""
    rm "$t/draft"; refuses "release not found" on tags/v1.1.0 release-promote
    echo "test-release-files: ok"
