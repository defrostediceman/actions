set shell := ["bash", "-euo", "pipefail", "-c"]

busybox := "docker.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028"
shellcheck := "docker.io/koalaman/shellcheck:v0.11.0@sha256:b9389b73c8f26f710a7171cb7d8848a34a9c1e07a7865e727c9ec4ce99f9a83f"
yq := "docker.io/mikefarah/yq:4.55.1@sha256:81391c62d49cfc1a6be02521edecf1ad096122868317d933d8e6b4fac43aa8e9"
actionlint := "docker.io/rhysd/actionlint:1.7.8@sha256:2e7e9ce013f9594aa06aaa5194070a6398bd07bd95f78d6ea3cb9bcee36ce90c"

import 'just/shared.just'

[private]
default:
    @just --list

ci: shellcheck actionlint action-just

# The actions' shell steps, as GitHub runs them
shellcheck:
    #!/usr/bin/env bash
    set -euo pipefail
    d=$(mktemp -d)
    trap 'rm -rf -- "$d"' EXIT
    just _actions > "$d/actions"
    mkdir "$d/steps"
    while IFS=$'\t' read -r file i; do
        jq -r --arg f "$file" --argjson i "$i" 'select(.file == $f) | .doc.runs.steps[$i].run' "$d/actions" > "$d/steps/${file%/action.yaml}-$i"
    done < <(jq -r '.file as $f | .doc.runs.steps | to_entries[] | select(.value.run) | "\($f)\t\(.key)"' "$d/actions")
    # the shared recipes that are bash scripts, such as checkout
    for r in $(just --justfile just/shared.just --summary); do
        body=$(just --justfile just/shared.just --show "$r" | awk -v r="$r" 'go { sub(/^    /, ""); print } $1 ~ "^" r "[: ]" { go = 1 }')
        if [[ $body == "#!/usr/bin/env bash"* && $body != *"{{{{"* ]]; then
            printf '%s\n' "$body" > "$d/steps/recipe-$r"
        fi
    done
    cd "$d/steps"
    podman run --rm -v "$d/steps:/src:ro,z" -w /src {{ shellcheck }} --shell=bash -- *

# Each action here installs just with setup-just's step, word for word, first, & runs no other just
action-just:
    #!/usr/bin/env bash
    set -euo pipefail
    actions=$(just _actions)
    jq -se '[.[] | select(.file == "setup-just/action.yaml") | .doc.runs.steps | length] == [1]' <<<"$actions" >/dev/null \
        || { echo "action-just: setup-just is not one step" >&2; exit 1; }
    bad=$(jq -sr '(.[] | select(.file == "setup-just/action.yaml") | .doc.runs.steps[0]) as $step | .[]
        | select(.doc.runs.steps[0] != $step) | .file' <<<"$actions")
    [[ -z $bad ]] || { printf '%s\naction-just: these do not start with setup-just'"'"'s step\n' "$bad" >&2; exit 1; }
    runs=$(jq -r '.file as $f | .doc.runs.steps[1:][].run // empty | split("\n")[] | "\($f): \(.)"' <<<"$actions")
    bad=$(grep -E ': (.*[[:space:];|&(])?just[[:space:]]' <<<"$runs" || true)
    [[ -z $bad ]] || { printf '%s\naction-just: these run a just of the job'"'"'s, not "$RUNNER_TEMP/just/just"\n' "$bad" >&2; exit 1; }
    echo "action-just: ok"

# Each action.yaml as a line of JSON, {file, doc}
[private]
_actions:
    @podman run --rm --network=none -v "{{ justfile_directory() }}:/src:ro,z" -w /src {{ yq }} -o=json -I=0 '{"file": filename, "doc": .}' */action.yaml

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

# Run in CI before ./setup-podman installs one: uses the runner's podman, & notes what must not change
test-podman-before:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ ! -e /usr/local/bin/podman ]]
    for i in 1 2 3; do podman run --rm {{ busybox }} true; sudo podman run --rm {{ busybox }} true; done
    find /etc/containers -maxdepth 1 -type f -exec sha256sum {} + > "$RUNNER_TEMP/containers.sums"
    stat -c %a /usr/local/bin > "$RUNNER_TEMP/bin.mode"

# Run in CI after ./setup-podman: it is the release pinned of podman MAJOR, by default the action's, that builds & runs
# a container, with root & without
test-podman major=`sed -n 's/^    default: "\(.*\)"$/\1/p' setup-podman/action.yaml`:
    #!/usr/bin/env bash
    set -euo pipefail
    podman run --rm --network=none {{ busybox }} true
    if [[ "${ACT:-}" != true ]]; then
        grep -q cgroupfs ~/.config/containers/containers.conf
        die() { echo "test-podman: $1" >&2; exit 1; }
        version=$(sed -nE 's/^FROM [^:@]+:([0-9.]+)@sha256:.*/\1/p' "setup-podman/{{ major }}/Containerfile")
        [[ "$version" == "{{ major }}".* ]] || die "podman {{ major }} is pinned to '$version'"
        dir=$(mktemp -d)
        printf 'FROM %s\nRUN echo built > /built\n' {{ busybox }} > "$dir/Containerfile"
        for as in "" sudo; do
            who=${as:-rootless}
            [[ $($as podman version --format '{{{{.Client.Version}}') == "$version" ]] || die "$who: not podman $version"
            # its own runtime & helpers, not the runner's older ones
            [[ $($as podman info --format '{{{{.Host.OCIRuntime.Path}} {{{{.Host.Conmon.Path}}') == "/usr/local/bin/crun /usr/local/lib/podman/conmon" ]] \
                || die "$who: $($as podman info --format '{{{{.Host.OCIRuntime.Path}} {{{{.Host.Conmon.Path}}')"
            root=$([[ -n "$as" ]] && echo /var/lib || echo "$HOME/.local/share")/containers/storage
            [[ $($as podman info --format '{{{{.Store.GraphRoot}}') == "$root" ]] || die "$who: its storage is not $root"
            $as podman build -q -t localhost/test-podman "$dir" >/dev/null
            [[ $($as podman run --rm localhost/test-podman cat /built) == built ]] || die "$who: the image is not what was built"
            # the network, by name
            $as podman run --rm {{ busybox }} wget -q -O /dev/null https://github.com || die "$who: no network"
        done
        podman run --rm --network=none {{ busybox }} true || die "rootless: not after root's podman"
        sudo curl -fsS --unix-socket /run/podman/podman.sock http://d/v5.0.0/libpod/version | grep -qF "\"$version\"" || die "the socket is another podman's"
        # each container's cleanup ends, which a lock of the older podman's would stop
        for try in {1..20}; do pgrep -f 'podman.* container cleanup' >/dev/null || break; sleep 0.5; done
        ! pgrep -af 'podman.* container cleanup' || die "cleanups hang"
        [[ $(</usr/local/share/setup-podman/version) == "$version" ]] || die "the install is not marked as whole"
        [[ -z $(docker ps -aq) ]] || die "the install left a container"
        # Docker's own runc, not the image's
        [[ ! -e /usr/local/bin/runc ]] || die "there is a runc in /usr/local/bin"
        docker run --rm {{ busybox }} true || die "docker does not run"
    fi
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
        # the root, which mounts as unlabeled_t without one
        grep -aqx "/ x security.selinux=system_u:object_r:root_t:s0" <<<"$listing"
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
    rm -f "$dir/out/sysext-test-1.0.raw"
    sysext SYSEXT_TREE="$dir/tree" SYSEXT_ID=fedora SYSEXT_LEVEL=7.3.9-300.fc45.x86_64
    inspect '
        [[ $(unsquashfs -cat /out/sysext-test-1.0.raw usr/lib/extension-release.d/extension-release.sysext-test) == $'\''ID=fedora\nSYSEXT_LEVEL=7.3.9-300.fc45.x86_64\nSYSEXT_SCOPE=system'\'' ]]'

    # units of its own, which systemd loads after the merge & restarts
    unit=$'[Unit]\nDefaultDependencies=no\nAfter=local-fs.target sysext-test-dep.service\n'
    u=$dir/units/usr/lib/systemd/system
    mkdir -p "$u"
    printf '%s' "$unit" > "$u/sysext-test.service"
    printf '%s' "$unit" > "$u/sysext-test-at@.service"
    printf '[Unit]\nDefaultDependencies=no\n' > "$u/sysext-test-dep.service"
    printf '[Unit]\nAfter=local-fs.target\n' > "$u/sysext-test-late.service"
    printf '[Unit]\nDefaultDependencies=no\nAfter=nftables.service\n' > "$u/sysext-test-host.service"
    printf '[Unit]\nDefaultDependencies=no\nAfter=local-fs.target \\\n  sysinit.target\n' > "$u/sysext-test-cont.service"
    printf '[Unit]\nDefaultDependencies=no\nDefaultDependencies=yes\n' > "$u/sysext-test-last.service"
    printf '[Unit]\n[Service]\nDefaultDependencies=no\n' > "$u/sysext-test-sect.service"
    printf '[Unit]\nDefaultDependencies=no\nAfter=sysext-test-late.service\n' > "$u/sysext-test-chain.service"
    printf '%s' "$unit" > "$u/sysext-test-drop.service"
    mkdir "$u/sysext-test-drop.service.d"
    printf '[Unit]\nAfter=basic.target\n' > "$u/sysext-test-drop.service.d/late.conf"
    printf '[Unit]\nDefaultDependencies=no\nAfter=sysinit.target\nAfter=\nAfter=local-fs.target\n' > "$u/sysext-test-reset.service"
    # a drop-in for a prefix of the name; one shadowed by a drop-in of its name nearer the unit
    printf '%s' "$unit" > "$u/sysext-test-pre-fix.service"
    mkdir "$u/sysext-test-pre-.service.d"
    printf '[Unit]\nAfter=basic.target\n' > "$u/sysext-test-pre-.service.d/late.conf"
    printf '%s' "$unit" > "$u/insttest-a@.service"
    mkdir "$u/insttest-@one.service.d"
    printf '[Unit]\nAfter=basic.target\n' > "$u/insttest-@one.service.d/late.conf"
    printf '%s' "$unit" > "$u/shadowtest-x.service"
    mkdir "$u/shadowtest-x.service.d" "$u/shadowtest-.service.d"
    printf '[Unit]\nAfter=basic.target\n' > "$u/shadowtest-.service.d/same.conf"
    printf '[Unit]\nAfter=local-fs.target\n' > "$u/shadowtest-x.service.d/same.conf"
    printf '[Unit]\nDefaultDependencies=no\nAfter=local-fs.target \\\n# sysinit.target\n  local-fs-pre.target\n' > "$u/sysext-test-comment.service"
    rm -f "$dir/out/sysext-test-1.0.raw"
    sysext SYSEXT_TREE="$dir/units" SYSEXT_RELOAD_MANAGER=1 SYSEXT_RESTART_UNITS="sysext-test.service  sysext-test-at@one.service"
    inspect '
        [[ $(unsquashfs -cat /out/sysext-test-1.0.raw usr/lib/extension-release.d/extension-release.sysext-test) == $'\''ID=_any\nSYSEXT_SCOPE=system\nEXTENSION_RELOAD_MANAGER=1\nEXTENSION_RESTART_UNITS=sysext-test.service sysext-test-at@one.service'\'' ]]'
    rm -f "$dir/out/sysext-test-1.0.raw"
    sysext SYSEXT_TREE="$dir/units" SYSEXT_RELOAD_MANAGER=1
    inspect '
        [[ $(unsquashfs -cat /out/sysext-test-1.0.raw usr/lib/extension-release.d/extension-release.sysext-test) == $'\''ID=_any\nSYSEXT_SCOPE=system\nEXTENSION_RELOAD_MANAGER=1'\'' ]]'
    rm -f "$dir/out/sysext-test-1.0.raw"
    sysext SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test.service
    inspect '
        [[ $(unsquashfs -cat /out/sysext-test-1.0.raw usr/lib/extension-release.d/extension-release.sysext-test) == $'\''ID=_any\nSYSEXT_SCOPE=system\nEXTENSION_RESTART_UNITS=sysext-test.service'\'' ]]'
    refuses "is ordered after sysinit.target" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test-reset.service
    refuses "is ordered after basic.target" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test-pre-fix.service
    refuses "is ordered after basic.target" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=insttest-a@one.service
    sysext SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=insttest-a@two.service >/dev/null
    sysext SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS="shadowtest-x.service sysext-test-comment.service" >/dev/null
    refuses "sysext-test-late.service needs DefaultDependencies=no" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test-late.service
    refuses "is ordered after nftables.service, which is not in the image" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test-host.service
    refuses "is ordered after sysinit.target" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test-cont.service
    refuses "sysext-test-last.service needs DefaultDependencies=no" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test-last.service
    refuses "sysext-test-sect.service needs DefaultDependencies=no" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test-sect.service
    refuses "sysext-test-late.service (which sysext-test-chain.service is ordered after) needs" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test-chain.service
    refuses "is ordered after basic.target" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=sysext-test-drop.service
    refuses "on one line" SYSEXT_TREE="$dir/units" SYSEXT_RESTART_UNITS=$'sysext-test.service\nsysext-test-at@x.service'
    refuses "SYSEXT_RELOAD_MANAGER is 1 or empty" SYSEXT_TREE="$dir/units" SYSEXT_RELOAD_MANAGER=yes
    for u in 'x;id.service' sysext-test sysext-test-at@.service ../x.service 'a$(id).service'; do
        refuses "is no unit name" SYSEXT_TREE="$dir/units" SYSEXT_RELOAD_MANAGER=1 SYSEXT_RESTART_UNITS="$u"
    done
    refuses "the image has no /usr/lib/systemd/system/other.service" SYSEXT_TREE="$dir/units" SYSEXT_RELOAD_MANAGER=1 SYSEXT_RESTART_UNITS=other.service
    refuses "the image has no /usr/lib/systemd/system/other@x.service or other@.service" SYSEXT_TREE="$dir/units" SYSEXT_RELOAD_MANAGER=1 SYSEXT_RESTART_UNITS=other@x.service

    # what would not merge, or merge nowhere
    just test-rpm-build "$dir/empty"
    refuses "neither /usr nor /opt" SYSEXT_RPMS="$dir/empty"
    install -D -m 0644 /dev/null "$dir/etc-tree/etc/sysext-test.conf"
    install -D -m 0644 /dev/null "$dir/etc-tree/usr/share/sysext-test/x"
    refuses "only /usr and /opt merge" SYSEXT_TREE="$dir/etc-tree"
    install -D -m 0644 /dev/null "$dir/own/usr/lib/extension-release.d/extension-release.sysext-test"
    refuses "the builder writes it" SYSEXT_TREE="$dir/own"
    refuses "needs SYSEXT_VERSION_ID" SYSEXT_TREE="$dir/tree" SYSEXT_ID=fedora
    refuses "is not an os-release SYSEXT_LEVEL" SYSEXT_TREE="$dir/tree" SYSEXT_ID=fedora SYSEXT_LEVEL=7.3.9-300.FC45
    refuses "mean nothing with SYSEXT_ID=_any" SYSEXT_TREE="$dir/tree" SYSEXT_LEVEL=1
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
    fresh() { rm -rf "$t/d"; mkdir "$t/d"; echo one > "$t/d/tool-linux-amd64"; echo two > "$t/d/tool-1.0-rc.1-1.x86_64.rpm"; }
    fresh; : > "$t/output"; shared release-hash "$t/d" >/dev/null
    sums=$(sed '1d;$d' "$t/output"); is "sums" "$(wc -l <<<"$sums")" 2
    SUMS=$sums shared release-recheck "$t/d"
    echo x >> "$t/d/tool-linux-amd64"; refuses "has changed" env SUMS="$sums" "${just[@]}" release-recheck "$t/d"
    fresh; touch "$t/d/more"; refuses "does not hold the files it should" env SUMS="$sums" "${just[@]}" release-recheck "$t/d"
    fresh; rm "$t/d/tool-linux-amd64"; refuses "does not hold the files it should" env SUMS="$sums" "${just[@]}" release-recheck "$t/d"
    refuses "SUMS is not set" env SUMS= "${just[@]}" release-recheck "$t/d"
    fresh; ln -s /etc/passwd "$t/d/link"; refuses "no plain file" shared release-hash "$t/d"
    fresh; mkdir "$t/d/sub"; refuses "no plain file" shared release-hash "$t/d"
    for name in "a b" "-rf" $'a\nb' '$(id)' .hidden 'a~b' a..b a. a:b 'a#b'; do fresh; touch -- "$t/d/$name"; refuses "no plain file" shared release-hash "$t/d"; done
    for name in SHA256SUMS SHA256SUMS.gpg x.sigstore.json x-provenance; do fresh; touch "$t/d/$name"; refuses "signing writes these" shared release-hash "$t/d"; done
    rm -rf "$t/d"; mkdir "$t/d"; refuses "is empty" shared release-hash "$t/d"

    # sums of the build's own, which signing an RPM makes wrong, in any format
    sums() { ( cd "$t/d" && SUMS=$(sha256sum -- *) && echo signed >> tool-1.0-rc.1-1.x86_64.rpm && export SUMS && RELEASE_SIGN_TEST=1 "${just[@]}" release-sums "$t/d" ); }
    for format in 'sha256sum *' 'sha256sum --tag *' 'sha256sum * | tr a-f A-F' 'sha256sum *.rpm | cut -d" " -f1' 'sha256sum * | sed "s/$/\r/"'; do
        fresh; ( cd "$t/d" && eval "$format" > "$t/own" ); cp "$t/own" "$t/d/own.txt"
        refuses "holds the sum tool-1.0-rc.1-1.x86_64.rpm had before" sums
    done
    fresh; ( cd "$t/d" && sha256sum tool-linux-amd64 > own.txt ); sums >/dev/null
    is "the sums of what is signed" "$(cd "$t/d" && sha256sum -c --quiet SHA256SUMS && wc -l < SHA256SUMS)" 3

    unsigned() { SUMS=$(cd "$t/d" && sha256sum -- *) RELEASE_UNSIGNED=1 "${just[@]}" release-sums "$t/d"; }

    # signed
    test=(env RELEASE_SIGN_TEST=1 "${just[@]}")
    fresh; refuses "no SHA256SUMS" "${test[@]}" release-sign "$t/d"
    unsigned >/dev/null; refuses "there already" unsigned
    refuses "test signing refused" env GITHUB_REF=refs/tags/v1.0.0 "${test[@]}" release-sign "$t/d"
    refuses "not on a tag" env GITHUB_REF=refs/heads/main "${just[@]}" release-sign "$t/d"
    refuses "WORKFLOW_REF is not set" env GITHUB_REF=refs/tags/v1.0.0 "${just[@]}" release-sign "$t/d"
    refuses "PROVENANCE names no bundle" env GITHUB_REF=refs/tags/v1.0.0 WORKFLOW_REF=x "${just[@]}" release-sign "$t/d"
    refuses "not exactly a release's files" shared release-files "$t/d"
    RELEASE_UNSIGNED=1 shared release-files "$t/d"
    "${test[@]}" release-sign "$t/d"
    is "signatures" "$(cd "$t/d" && echo *.sigstore.json)" "SHA256SUMS.sigstore.json tool-1.0-rc.1-1.x86_64.rpm.sigstore.json tool-linux-amd64.sigstore.json"
    refuses "not exactly a release's files" "${test[@]}" release-sign "$t/d"
    "${test[@]}" release-files "$t/d"
    refuses "not exactly a release's files" shared release-files "$t/d"
    refuses "not exactly a release's files" env RELEASE_UNSIGNED=1 "${just[@]}" release-files "$t/d"
    # one that came after the sums is refused before anything is signed
    fresh; unsigned >/dev/null; touch "$t/d/more"; refuses "not exactly a release's files" "${test[@]}" release-sign "$t/d"
    is "signed" "$(cd "$t/d" && ls | grep -c sigstore || true)" 0

    # signed as in a release, by a stand-in for podman that keeps what cosign is asked
    mkdir "$t/cosign"
    cat > "$t/cosign/podman" <<'SH'
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(printf '%s\n' "$@" | sed -nE 's/^(.*):\/release(:ro)?$/\1/p')
    if [[ "$*" != */cosign:* ]]; then echo "$*" >> "$FAKE/rpm.log"; [[ ! -e "$FAKE/unsigned" ]] || { echo "not signed by the published key" >&2; exit 1; }; exit; fi
    while [[ "$1" != */cosign:* ]]; do echo "$1" >> "$FAKE/podman"; shift; done; shift
    echo "$*" >> "$FAKE/cosign.log"
    case "$1" in
        sign-blob) while [[ "$1" != --bundle ]]; do shift; done; echo signed > "$dir/$2" ;;
        verify-*) ! grep -qsxF -- "${*: -1}" "$FAKE/bad" || { echo "bad signature" >&2; exit 1; } ;;
    esac
    SH
    chmod +x "$t/cosign/podman"
    echo '{}' > "$t/bundle"
    keyless=(env PATH="$t/cosign:$PATH" FAKE="$t" GITHUB_REF=refs/tags/v1.1.0 WORKFLOW_REF=w/a/.github/workflows/release.yaml@refs/heads/main PROVENANCE="$t/bundle" "${just[@]}")
    fresh; unsigned >/dev/null; : > "$t/output"; "${keyless[@]}" release-sign "$t/d"
    # the last it gave: a job's output is the last of its name
    final=$(awk '/^sums<</ {s = ""; on = 1; next} /^END_OF_SUMS$/ {on = 0} on {s = s $0 "\n"} END {printf "%s", s}' "$t/output")
    # before any of it is public, the RPMs' own signatures
    cp -r "$t/d" "$t/rpms"; rm "$t/rpms/SHA256SUMS" "$t/rpms/"*.sigstore.json
    SUMS=$(cd "$t/rpms" && sha256sum -- *) "${keyless[@]}" release-sums "$t/rpms" >/dev/null
    grep -qF "$t/rpms:/rpms:ro" "$t/rpm.log" || die "the RPMs' own signatures were not looked at"
    rm "$t/rpms/SHA256SUMS"; touch "$t/unsigned"
    refuses "not signed by the published key" env SUMS="$(cd "$t/rpms" && sha256sum -- *)" "${keyless[@]}" release-sums "$t/rpms"
    [[ ! -e "$t/rpms/SHA256SUMS" ]] || die "sums of an RPM that is not signed"
    rm "$t/unsigned"
    grep -qx ACTIONS_ID_TOKEN_REQUEST_TOKEN "$t/podman" || die "cosign is not given the job's identity"
    pins='--certificate-oidc-issuer https://token.actions.githubusercontent.com --certificate-identity https://github.com/w/a/.github/workflows/release.yaml@refs/heads/main --certificate-github-workflow-repository o/r --certificate-github-workflow-ref refs/tags/v1.1.0'
    for f in SHA256SUMS tool-1.0-rc.1-1.x86_64.rpm tool-linux-amd64; do
        grep -qxF -- "sign-blob --yes --bundle $f.sigstore.json $f" "$t/cosign.log" || die "$f was not signed"
        grep -qxF -- "verify-blob $pins --bundle $f.sigstore.json $f" "$t/cosign.log" || die "$f was not verified: $(< "$t/cosign.log")"
        [[ "$f" == SHA256SUMS ]] || grep -qxF -- "verify-blob-attestation $pins --type slsaprovenance1 --bundle r-v1.1.0-provenance.sigstore.json $f" "$t/cosign.log" \
            || die "the provenance of $f was not verified"
    done
    # under act a tag's run is a dry run
    cp -r "$t/d" "$t/act"; rm "$t/act/"*.sigstore.json
    ACT=true RELEASE_SIGN_TEST=1 GITHUB_OUTPUT='' "${keyless[@]}" release-sign "$t/act" >/dev/null || die "no test signing under act"
    cp -r "$t/d" "$t/two"; echo garbage > "$t/two/zz-provenance.sigstore.json"
    refuses "not exactly a release's files" "${keyless[@]}" release-verify "$t/two"
    rm "$t/two/zz-provenance.sigstore.json"; mv "$t/two/r-v1.1.0-provenance.sigstore.json" "$t/two/r-v1.0.0-provenance.sigstore.json"
    "${keyless[@]}" release-verify "$t/two" >/dev/null; grep -q r-v1.0.0-provenance "$t/cosign.log" && die "another release's provenance was read"
    # a bundle named from the working directory
    cp "$t/bundle" "$t/repo/bundle"; cp -r "$t/act" "$t/relative"; rm "$t/relative/"*.sigstore.json
    GITHUB_OUTPUT='' "${keyless[@]::6}" PROVENANCE=bundle "${keyless[@]:6}" release-sign "$t/relative" >/dev/null; rm "$t/repo/bundle"
    echo tool-linux-amd64 > "$t/bad"; refuses "bad signature" "${keyless[@]}" release-verify "$t/d"; rm "$t/bad"
    touch "$t/d/more"; refuses "not exactly a release's files" shared release-files "$t/d"; rm "$t/d/more"
    cp -r "$t/d" "$t/changed"; echo x >> "$t/changed/tool-linux-amd64"; refuses "FAILED" shared release-files "$t/changed"

    # the notes: titles only, since the last final release
    commit "feat: one"; tag v1.0.0; commit "feat: two"; tag v1.1.0-rc.1; commit $'fix: three\n\nbody'; tag v1.1.0
    is "notes" "$(shared release-notes v1.1.0)" $'* fix: three\n* feat: two\n\n**Full changelog**: https://github.com/o/r/compare/v1.0.0...v1.1.0'
    is "the first release's notes" "$(shared release-notes v1.0.0)" "* feat: one"
    refuses "no tag v9.0.0 here" shared release-notes v9.0.0
    git clone -q --depth 1 --branch v1.1.0 "file://$t/repo" "$t/shallow" 2>/dev/null
    refuses "the history is cut off" {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/shallow" release-notes v1.1.0

    # drafted & published, against GitHub's releases as JSON in a file
    mkdir "$t/bin"
    cat > "$t/bin/gh" <<'SH'
    #!/usr/bin/env bash
    set -euo pipefail
    [[ ! -e "$FAKE/down" ]] || { echo "HTTP 502" >&2; exit 1; }
    db=$FAKE/releases
    edit() { jq "$@" "$db" > "$db.new"; mv "$db.new" "$db"; }
    case "$*" in
        "api repos/o/r/commits/refs/tags/"*" --jq .sha") cat "$FAKE/commit" ;;
        "api --paginate repos/o/r/releases?per_page=100") cat "$db" ;;
        "api --paginate repos/o/r/releases/"*"/assets?per_page=100") id=${3#repos/o/r/releases/}; jq --argjson id "${id%%/*}" '.[] | select(.id == $id) | .assets' "$db" ;;
        "api -X DELETE repos/o/r/releases/"*) echo "$*" >> "$FAKE/calls"; edit --argjson id "${4##*/}" 'map(select(.id != $id))' ;;
        "api -X PATCH repos/o/r/releases/"*" -f tag_name=v"*" -F draft=false -f make_latest="*)
            echo "$*" >> "$FAKE/calls"; edit --argjson id "${4##*/}" 'map(if .id == $id then .draft = false else . end)' ;;
        "release create "*)
            echo "$*" >> "$FAKE/calls"
            [[ "$*" == *" --draft "* && "$*" == *" --verify-tag "* ]] || { echo "gh: no draft" >&2; exit 1; }
            pre=false; [[ "$*" != *" --prerelease "* ]] || pre=true
            assets=$(for f in "$@"; do [[ "$f" != ./* ]] || sha256sum "$f"; done | jq -Rn '[inputs | split("  ./") | {name: .[1], digest: ("sha256:" + .[0]), state: "uploaded"}]')
            edit --arg tag "$3" --argjson pre "$pre" --argjson assets "$assets" '. + [{id: ((map(.id) | max // 0) + 1), tag_name: $tag, draft: true, prerelease: $pre, assets: $assets}]' ;;
        *) echo "gh: unexpected: $*" >&2; exit 1 ;;
    esac
    SH
    chmod +x "$t/bin/gh"
    export PATH="$t/bin:$PATH" FAKE=$t
    GITHUB_SHA=$(git -C "$t/repo" rev-parse HEAD); export GITHUB_SHA
    echo "$GITHUB_SHA" > "$t/commit"; echo '[]' > "$t/releases"; : > "$t/calls"
    SUMS=$(cd "$t/d" && sha256sum -- *); export SUMS
    is "the signing job's sums" "$final" "$SUMS"
    on() { local ref=$1; shift; env GITHUB_REF="refs/$ref" "${just[@]}" "$@"; }
    state() { jq -c '[.[] | [.id, .tag_name, .draft, .prerelease, (.assets | length)]]' "$t/releases"; }
    # before any of it
    ref=w/a/.github/workflows/release.yaml@refs/heads/main
    start() { : > "$t/output"; JOB="{\"workflow_ref\": \"${2-$ref}\"}" WORKFLOW_REF=$ref on "tags/$1" release-start >/dev/null && cat "$t/output"; }
    zeros=0000000000000000000000000000000000000000
    is "what follows the last release" "$(start v1.1.0)" "from=$(git -C "$t/repo" rev-parse 'v1.0.0^{commit}')"
    is "a prerelease" "$(start v1.1.0-rc.1)" "from=$(git -C "$t/repo" rev-parse 'v1.0.0^{commit}')"
    is "the first release" "$(start v1.0.0)" "from=$zeros"
    git -C "$t/repo" tag -a -m x v0.9.0 'v1.0.0^{commit}'; commit "fix: four"; tag v1.1.1
    is "the highest of several" "$(start v1.1.1)" "from=$(git -C "$t/repo" rev-parse 'v1.1.0^{commit}')"
    git -C "$t/repo" tag -d v1.1.1 v0.9.0 >/dev/null; git -C "$t/repo" reset -q --hard HEAD~1
    for called in w/a/.github/workflows/release.yaml@refs/heads/x w/a/.github/workflows/release.yaml@refs/tags/v1 x/a/.github/workflows/release.yaml@refs/heads/main; do
        refuses "call it as $ref" start v1.1.0 "$called"
    done
    refuses "a workflow GitHub does not name" env JOB='{}' WORKFLOW_REF=$ref GITHUB_REF=refs/tags/v1.1.0 "${just[@]}" release-start
    refuses "not on a tag" env JOB='{}' WORKFLOW_REF=$ref GITHUB_REF=refs/heads/main "${just[@]}" release-start
    refuses "the history is cut off" env JOB="{\"workflow_ref\": \"$ref\"}" WORKFLOW_REF=$ref GITHUB_REF=refs/tags/v1.1.0 \
        {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/shallow" release-start
    echo '[{"id": 1, "tag_name": "v1.1.0", "draft": true}]' > "$t/releases"; start v1.1.0 >/dev/null
    echo '[{"id": 1, "tag_name": "v1.1.0", "draft": false}]' > "$t/releases"; refuses "is published already" start v1.1.0
    echo '[]' > "$t/releases"
    refuses "not on a tag" on heads/main release-draft "$t/d"
    refuses "is not vMAJOR.MINOR.PATCH" on tags/v1 release-draft "$t/d"
    refuses "SUMS is not set" env SUMS= GITHUB_REF=refs/tags/v1.1.0 "${just[@]}" release-draft "$t/d"
    # what was signed, put in place of again, with sums & signatures that agree with each other
    cp -r "$t/d" "$t/swapped"; echo x > "$t/swapped/tool-linux-amd64"
    ( cd "$t/swapped" && sha256sum tool-1.0-rc.1-1.x86_64.rpm tool-linux-amd64 > SHA256SUMS )
    shared release-files "$t/swapped" >/dev/null; refuses "has changed" on tags/v1.1.0 release-draft "$t/swapped"
    mkdir "$t/unsigned"; cp "$t/d/tool-linux-amd64" "$t/d/SHA256SUMS" "$t/unsigned"
    refuses "not exactly a release's files" env SUMS="$(cd "$t/unsigned" && sha256sum -- *)" GITHUB_REF=refs/tags/v1.1.0 "${just[@]}" release-draft "$t/unsigned"
    echo 0000 > "$t/commit"; refuses "now names 0000" on tags/v1.1.0 release-draft "$t/d"
    refuses "now names 0000" on tags/v1.1.0 release-promote; echo "$GITHUB_SHA" > "$t/commit"
    refuses "is not vMAJOR.MINOR.PATCH" on tags/v1 release-promote
    touch "$t/down"; refuses "HTTP 502" on tags/v1.1.0 release-draft "$t/d"; rm "$t/down"
    refuses "has no draft" on tags/v1.1.0 release-promote
    ACT=true on heads/main release-draft "$t/d" | grep -q "under act" || die "drafted under act"
    ACT=true on heads/main release-promote | grep -q "under act" || die "published under act"
    is "so far: calls" "$(< "$t/calls")" ""
    on tags/v1.1.0 release-draft "$t/d"; is "a draft" "$(state)" '[[1,"v1.1.0",true,false,7]]'
    on tags/v1.1.0 release-draft "$t/d"; is "a draft left is replaced" "$(grep -c DELETE "$t/calls") $(state)" '1 [[1,"v1.1.0",true,false,7]]'
    # an upload that failed, or a file changed since
    cp "$t/releases" "$t/whole"
    for broken in '.[0].assets[0].state = "starter"' 'del(.[0].assets[0])' '.[0].assets[0].digest = "sha256:0"' '.[0].assets += [{name: "x", digest: "sha256:0", state: "uploaded"}]'; do
        jq "$broken" "$t/whole" > "$t/releases"; refuses "does not hold the files that were signed" on tags/v1.1.0 release-promote
    done
    jq '. + [.[0] | .id = 2]' "$t/whole" > "$t/releases"; refuses "more than one release" on tags/v1.1.0 release-promote
    cp "$t/whole" "$t/releases"; on tags/v1.1.0 release-promote; is "published" "$(state)" '[[1,"v1.1.0",false,false,7]]'
    : > "$t/calls"; on tags/v1.1.0 release-promote; refuses "is published already" on tags/v1.1.0 release-draft "$t/d"
    is "published already: calls" "$(< "$t/calls")" ""
    on tags/v1.1.0-rc.1 release-draft "$t/d"; is "a prerelease" "$(state)" '[[1,"v1.1.0",false,false,7],[2,"v1.1.0-rc.1",true,true,7]]'
    # with these published: is it the latest
    latest() {
        local tag=$1; shift; : > "$t/calls"
        jq --arg tag "$tag" '[.[0] | .id = 1 | .tag_name = $tag | .draft = true] + [$ARGS.positional | to_entries[] | {id: (.key + 2), tag_name: .value, draft: false, prerelease: (.value | contains("-"))}]
            + [{id: 99, tag_name: "v99.0.0", draft: true, prerelease: false}]' "$t/whole" --args "$@" > "$t/releases"
        on "tags/$tag" release-promote >/dev/null; sed 's/.*make_latest=//' "$t/calls"
    }
    is "the highest" "$(latest v1.10.0 v1.9.0)" true
    is "the first" "$(latest v1.0.0)" true
    is "an older line" "$(latest v1.0.1 v1.10.0 v1.2.0)" false
    is "a prerelease" "$(latest v2.0.0-rc.1 v1.10.0)" false
    echo "test-release-files: ok"

# Run in CI: release-verify accepts a real public release, & refuses it as another repository's,
# tag's or workflow's
test-release-verify:
    #!/usr/bin/env bash
    set -euo pipefail
    d=$(mktemp -d)
    trap 'rm -rf -- "$d"' EXIT
    repo=defrostediceman/spawnah tag=v0.9.1
    get() { curl -fsSL --retry 3 -o "$d/$1" "https://github.com/$repo/releases/download/$tag/$1"; }
    get SHA256SUMS
    for f in SHA256SUMS $(awk '{print $2}' "$d/SHA256SUMS"); do [[ "$f" == SHA256SUMS ]] || get "$f"; get "$f.sigstore.json"; done
    get "spawnah-$tag-provenance.sigstore.json"
    verify() {
        env GITHUB_REPOSITORY=$repo GITHUB_REF=refs/tags/$tag WORKFLOW_REF=$repo/.github/workflows/release.yml@refs/tags/$tag GITHUB_OUTPUT= "$@" \
            {{ quote(just_executable()) }} --justfile just/shared.just release-verify "$d"
    }
    refuses() {
        local why=$1 out; shift
        if out=$(verify "$@" 2>&1); then echo "test-release-verify: accepted $*" >&2; exit 1; fi
        grep -qF -- "$why" <<<"$out" || { echo "test-release-verify: refused, but not for '$why': $out" >&2; exit 1; }
    }
    verify
    refuses "expected GithubWorkflowRepository" GITHUB_REPOSITORY=o/r
    refuses "expected GithubWorkflowRef" GITHUB_REF=refs/tags/v0.9.0
    refuses "no matching CertificateIdentity" WORKFLOW_REF=defrostediceman/actions/.github/workflows/release.yaml@refs/heads/main
    # the RPMs' own signatures, by the published key
    just --justfile just/shared.just rpm-verify "$d"
    mkdir "$d/none"; just test-rpm-build "$d/none"
    if out=$(just --justfile just/shared.just rpm-verify "$d/none" 2>&1); then echo "test-release-verify: accepted an unsigned RPM" >&2; exit 1; fi
    grep -qF "not signed by the published key" <<<"$out" || { echo "test-release-verify: $out" >&2; exit 1; }
    echo "test-release-verify: ok"

# Run in CI: a dry run signs a copy of a build's files, RPMs too, & refuses what a release would
test-release-dry-run:
    #!/usr/bin/env bash
    set -euo pipefail
    d=$(mktemp -d)
    trap 'rm -rf -- "$d"' EXIT
    just test-rpm-build "$d/built"
    echo tool > "$d/built/tool"
    before=$(sha256sum "$d/built/"*)
    dry() { just --justfile just/shared.just release-dry-run "$d/built" 2>&1; }
    out=$(dry) || { echo "$out" >&2; exit 1; }
    for said in "2 files unchanged" "1 RPMs signed" "SHA256SUMS.gpg, by" "4 files signed" "release-dry-run: 8 files"; do
        grep -qF -- "$said" <<<"$out" || { echo "test-release-dry-run: not '$said': $out" >&2; exit 1; }
    done
    [[ "$(sha256sum "$d/built/"*)" == "$before" ]] || { echo "test-release-dry-run: it changed the build" >&2; exit 1; }
    ( cd "$d/built" && sha256sum -- * > checksums.txt )
    if out=$(dry); then echo "test-release-dry-run: accepted sums of unsigned RPMs" >&2; exit 1; fi
    grep -qF "had before it was signed" <<<"$out" || { echo "test-release-dry-run: $out" >&2; exit 1; }
    echo "test-release-dry-run: ok"

# Run in CI: SHA256SUMS.gpg is written only by the published key's private half, & checked as
# systemd-pull checks it; with no key there is none, & a .raw image is refused
test-release-sums-sign:
    #!/usr/bin/env bash
    set -euo pipefail
    t=$(mktemp -d)
    trap 'rm -rf -- "$t"' EXIT
    unset ACT GITHUB_REF RELEASE_SIGN_TEST SUMS_SIGNING_KEY
    sign() { just --justfile just/shared.just release-sums-sign "$t/d" 2>&1; }
    die() { echo "test-release-sums-sign: $1" >&2; exit 1; }
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then die "accepted: $why"; fi
        grep -qF -- "$why" <<<"$out" || die "refused, but not for '$why': $out"
    }
    fresh() { rm -rf "$t/d"; mkdir "$t/d"; echo one > "$t/d/tool"; (cd "$t/d" && sha256sum tool > SHA256SUMS); }
    fresh; rm "$t/d/SHA256SUMS"; refuses "no SHA256SUMS" sign
    fresh; out=$(sign); grep -qF "no SUMS_SIGNING_KEY" <<<"$out" || die "$out"
    [[ ! -e "$t/d/SHA256SUMS.gpg" ]] || die "signed with no key"
    for image in tool_1.0_x86-64.raw{,.xz}; do
        fresh; : > "$t/d/$image"; refuses "which a release with a .raw image needs" sign
    done
    # another key than the published one's
    export GNUPGHOME=$t/gnupg
    mkdir -m 700 "$GNUPGHOME"
    gpg -q --batch --passphrase "" --quick-gen-key "not the published key" ed25519 sign 1d
    other=$(gpg -q --batch --armor --export-secret-keys)
    fresh; refuses "is not the key of SUMS-GPG-KEY-defrostediceman" env SUMS_SIGNING_KEY="$other" just --justfile just/shared.just release-sums-sign "$t/d"
    [[ ! -e "$t/d/SHA256SUMS.gpg" ]] || die "signed with another key"
    fresh; refuses "test signing refused" env GITHUB_REF=refs/tags/v1.0.0 RELEASE_SIGN_TEST=1 just --justfile just/shared.just release-sums-sign "$t/d"
    fresh; RELEASE_SIGN_TEST=1 sign >/dev/null
    [[ -s "$t/d/SHA256SUMS.gpg" ]] || die "no SHA256SUMS.gpg"
    refuses "there already" env RELEASE_SIGN_TEST=1 just --justfile just/shared.just release-sums-sign "$t/d"
    # a release's files are exactly these, SHA256SUMS.gpg signed as the rest
    refuses "not exactly a release's files" env RELEASE_SIGN_TEST=1 GITHUB_OUTPUT= just --justfile just/shared.just release-files "$t/d"
    RELEASE_UNSIGNED=1 GITHUB_OUTPUT= just --justfile just/shared.just release-files "$t/d" >/dev/null
    echo "test-release-sums-sign: ok"

# Run in CI: the release workflow keeps what makes it safe, which no run of it before a release would show
test-release-workflow:
    #!/usr/bin/env bash
    set -euo pipefail
    json() { podman run --rm -i --network=none {{ yq }} -o=json . < "$1"; }
    release=$(json .github/workflows/release.yaml) promote=$(json .github/workflows/promote.yaml) step=$(json release-step/action.yaml)
    holds() {
        local what=$1 doc=$2 want=$3
        [[ "$(jq "$want" <<<"$doc")" == true ]] || { echo "test-release-workflow: not so: $what" >&2; exit 1; }
    }
    steps='def step($s): (.uses // "") == "defrostediceman/actions/release-step@main" and .with.step == $s;'
    holds "each job's permissions, & none above them" "$release" '.permissions == {} and (.jobs | map_values(.permissions)) == {
        verify: {contents: "read"}, check: {contents: "read"}, build: {contents: "read"},
        sign: {attestations: "write", "id-token": "write"}, draft: {contents: "write"}, promote: {contents: "write"}}'
    holds "only sign has the release environment" "$release" '[.jobs | to_entries[] | select(.value.environment) | [.key, .value.environment]] == [["sign", "release"]]'
    holds "no secret named but sign's key" "$release" '[paths(strings) as $p | select(getpath($p) | test("secrets")) | [$p, getpath($p)]] == [[["jobs", "sign", "steps", 2, "with", "key"], "${{{{ secrets.RPM_SIGNING_KEY }}"], [["jobs", "sign", "steps", 4, "with", "key"], "${{{{ secrets.SUMS_SIGNING_KEY }}"]]'
    holds "podman is readied for the steps that use it" "$step" '.runs.steps[1].if == "inputs.step == '"'"'sums'"'"' || inputs.step == '"'"'sums-sign'"'"' || inputs.step == '"'"'sign'"'"' || inputs.step == '"'"'dry-run'"'"'"'
    holds "which steps may be left out, & when" "$release" '(.jobs | map_values([.steps[].if])) == {
        verify: [null, null, null], check: [null, "inputs.lint", null, null, null], build: [null, null, null, null, null, null],
        sign: [null, null, "${{{{ !github.event.repository.private && hashFiles('"'"'release/*.rpm'"'"') != '"'"''"'"' }}", null,
            "${{{{ !github.event.repository.private }}", "${{{{ !github.event.repository.private }}", "${{{{ !github.event.repository.private }}", null, null],
        draft: [null, null, null], promote: [null]}'
    holds "unsigned is for a private repository" "$release" '[.jobs[].steps[].with.unsigned // empty] == ["${{{{ github.event.repository.private }}", "${{{{ github.event.repository.private }}", "${{{{ github.event.repository.private }}"]'
    for action in lint rpm-sign sysext release-step; do
        holds "$action installs the podman it runs, with no key at hand" "$(json "$action/action.yaml")" '.runs.steps[1] | (.run | test("setup-podman install-podman")) and ((.env // {}) | tostring | test("key"; "i") | not)'
    done
    holds "a release is checked & built with the podman pull requests use" "$release" '[.jobs | to_entries[] | .key as $j | .value.steps[] | select((.uses // "") | test("setup-podman")) | [$j, .with]] == [["check", null], ["build", null]]'
    holds "no checkout keeps a token" "$release" '[.jobs[].steps[] | select((.uses // "") | test("checkout")) | .with] | length == 4 and all(. == {"fetch-depth": 0})'
    holds "no environment variables but the jobs' steps'" "$release" '.env == null and ([.jobs[].env // empty] == [])'
    holds "RPMs are signed with the real key" "$release" '[.jobs.sign.steps[2].with] == [{dir: "release", key: "${{{{ secrets.RPM_SIGNING_KEY }}"}]'
    holds "nothing after verify but by way of it" "$release" '(.jobs | map_values(.needs)) == {verify: null, check: "verify", build: ["verify", "check"], sign: "build", draft: "sign", promote: ["sign", "draft"]}'
    holds "no job runs whatever came before" "$release" '[.jobs[] | .if // empty] == ["inputs.promote"] and ([.. | .["continue-on-error"]? // empty] == [])'
    holds "no caller's code in verify, sign, draft or promote" "$release" '[.jobs | .verify, .sign, .draft, .promote | .steps[] | select(.run)] == []'
    holds "sign checks nothing out" "$release" '[.jobs.sign.steps[].uses | select(test("checkout"))] == []'
    holds "verify reads the tag, then the workflow called" "$release" "$steps"'.jobs.verify.steps | (.[1].uses == "defrostediceman/actions/verify-tag@main") and (.[2] | step("start") and .with.job == "${{{{ toJSON(job) }}" and .with["workflow-ref"] == "defrostediceman/actions/.github/workflows/release.yaml@refs/heads/main")'
    holds "sign checks the build's sums first" "$release" "$steps"'.jobs.sign.steps | (.[0].uses | startswith("actions/download-artifact@")) and (.[1] | step("recheck") and .with.sums == "${{{{ needs.build.outputs.sums }}" and .if == null)'
    holds "sign signs as the workflow verify wants" "$release" "$steps"'[.jobs.verify.steps[], .jobs.sign.steps[] | .with["workflow-ref"] // empty] | length == 2 and .[0] == .[1]'
    holds "RPMs, sums, their OpenPGP signature, provenance, signatures, in that order" "$release" '[.jobs.sign.steps[] | .with.step // (.uses | sub("@.*"; "") | sub(".*/"; ""))] == ["download-artifact", "recheck", "rpm-sign", "sums", "sums-sign", "attest", "sign", "files", "upload-artifact"]'
    holds "draft & promote take what sign gave" "$release" "$steps"'[.jobs.draft.steps[], .jobs.promote.steps[] | select(step("draft") or step("promote")) | .with.sums] == ["${{{{ needs.sign.outputs.sums }}", "${{{{ needs.sign.outputs.sums }}"]'
    holds "the shared actions at main, & the others by their commit" "$release" '[.jobs[].steps[].uses // empty | select(test("^(defrostediceman/actions/[a-z-]+@main|actions/[a-z-]+@[0-9a-f]{40})$") | not)] == []'
    group=$(jq -c .jobs.draft.concurrency <<<"$release")
    [[ "$group" == *'github.ref '* && "$(jq -c .jobs.promote.concurrency <<<"$release")" == "$group" && "$(jq -c .jobs.promote.concurrency <<<"$promote")" == "$group" ]] \
        || { echo "test-release-workflow: not so: drafts & promotions of a tag take turns" >&2; exit 1; }
    holds "promote.yaml takes its sums & no more than it needs" "$promote" '.permissions == {} and .jobs.promote.permissions == {contents: "write"} and (.jobs.promote.steps | length) == 1 and .jobs.promote.steps[0].with == {step: "promote", sums: "${{{{ inputs.sums }}"}'
    holds "the step gives the token to those that need it" "$step" '.runs.steps[2].env.GH_TOKEN | contains("start") and contains("draft") and contains("promote") and (contains("sign") | not)'
    # the check job's own script, with stand-ins for just
    t=$(mktemp -d)
    trap 'rm -rf -- "$t"' EXIT
    printf '#!/bin/sh\necho "$*"\n' > "$t/just"; chmod +x "$t/just"
    script=$(jq -r '.jobs.check.steps[-1].run' <<<"$release")
    check() { PATH="$t:$PATH" CHECK=$1 bash -eo pipefail -c "$script"; }
    for names in "ci e2e" $'ci\ne2e\n' $'\n ci\te2e '; do [[ "$(check "$names")" == "ci e2e" ]] || { echo "test-release-workflow: check ran $(check "$names")" >&2; exit 1; }; done
    for none in "" $' \n'; do if check "$none" >/dev/null 2>&1; then echo "test-release-workflow: no check passed" >&2; exit 1; fi; done
    echo "test-release-workflow: ok"

# Run in CI: under act a step is given the copy of the shared actions that act itself uses, & only
# when there is one
test-act:
    #!/usr/bin/env bash
    set -euo pipefail
    t=$(mktemp -d)
    trap 'rm -rf -- "$t"' EXIT
    git init -q -b main "$t/repo"
    mkdir -p "$t/repo/.github/workflows"
    cat > "$t/repo/.github/workflows/ci.yaml" <<'YAML'
    on: pull_request
    jobs:
      t:
        runs-on: ubuntu-24.04
        steps:
          - run: echo "a step has ACTIONS=<${ACTIONS:-}>"
    YAML
    cd "$t/repo"
    git add -A
    git -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false commit -q -m "ci: test"
    git update-ref refs/remotes/origin/main HEAD
    git remote add origin https://github.com/o/r
    run() { {{ quote(just_executable()) }} --justfile {{ quote(justfile_directory() / "just/shared.just") }} --working-directory "$PWD" act > "$t/log" 2>&1 || { cat "$t/log" >&2; exit 1; }; }
    gives() { grep -qF "a step has ACTIONS=<$1>" "$t/log" || { echo "test-act: a step was not given ACTIONS=<$1>:" >&2; cat "$t/log" >&2; exit 1; }; }
    ACTIONS={{ quote(justfile_directory()) }} run
    gives {{ quote(justfile_directory()) }}
    ACTIONS= run
    gives ""
    echo "test-act: ok"
