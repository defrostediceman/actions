set shell := ["bash", "-euo", "pipefail", "-c"]

busybox := "docker.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028"
shellcheck := "docker.io/koalaman/shellcheck:v0.11.0@sha256:b9389b73c8f26f710a7171cb7d8848a34a9c1e07a7865e727c9ec4ce99f9a83f"
shfmt := "docker.io/mvdan/shfmt:v3.15.0@sha256:4c931dbe323812524e4ca7bd8d845eca0733067ad89123d518d2a4aa5c886a25"
yq := "docker.io/mikefarah/yq:4.55.1@sha256:81391c62d49cfc1a6be02521edecf1ad096122868317d933d8e6b4fac43aa8e9"
registry_image := shell(_pin, justfile_directory() / "Containerfile", "registry")
actionlint := "docker.io/rhysd/actionlint:1.7.8@sha256:2e7e9ce013f9594aa06aaa5194070a6398bd07bd95f78d6ea3cb9bcee36ce90c"

import 'just/shared.just'

[private]
default:
    @just --list

ci: shellcheck _recipes actionlint action-just digests pins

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
    cd "$d/steps"
    podman run --rm -v "$d/steps:/src:ro,z" -w /src {{ shellcheck }} --shell=bash -- *

# Find mistakes in the shell inside every recipe, in what a recipe runs in a container, between << 'EOF' & EOF, & in mkosi's
# script: shellcheck, shfmt & actionlint don't look there by themselves. Text that is no shell must end in another word than EOF
[private]
_recipes:
    #!/usr/bin/env bash
    set -euo pipefail
    d=$(mktemp -d)
    trap 'rm -rf -- "$d"' EXIT
    mkdir "$d/scripts" "$d/lines"
    cp mkosi/mkosi.postinst "$d/scripts"
    files=$(git ls-files '*justfile')
    for file in $files; do
        just --justfile "$file" --fmt --check
        just --justfile "$file" --dump --dump-format json > "$d/dump"
        # a {{{{ variable }} becomes what it is, any other {{{{ }} a word
        names=$(jq -r '.assignments | keys[]' "$d/dump") values='{}'
        for name in $names; do
            value=$(just --justfile "$file" --evaluate "$name")
            values=$(jq -c --arg name "$name" --arg value "$value" '.[$name] = $value' <<< "$values")
        done
        dir=$(dirname "$file")
        mkdir -p "$d/scripts/$dir" "$d/lines/$dir"
        # a recipe is a script, or else lines that just runs one by one, where @ & - in front are just's own
        paths=$(jq -er --arg dir "$dir" '.. | objects | select(.namepath and .body != [])
            | "\(if .shebang then "scripts" else "lines" end)/\($dir)/\(.namepath)"' "$d/dump")
        for path in $paths; do
            jq -r --arg name "${path##*/}" --argjson values "$values" '.. | objects | select(.namepath == $name) | .shebang as $script
                | [.body[] | map(strings // (.[0] | arrays | select(.[0] == "variable") | $values[.[1]]) // "just_value") | join("")
                    | if $script then . else sub("^[@-]+"; "") end]
                | if $script and (.[0] | startswith("#!") | not) then "#!/bin/bash -e", .[] else .[] end' "$d/dump" > "$d/$path"
            inside=$(awk "/<< ['\"]EOF/ { f = 1; next } /^EOF\$/ { f = 0 } f" "$d/$path")
            [[ -z $inside ]] || printf '#!/bin/bash -e\n%s\n' "$inside" > "$d/$path-inside"
        done
    done
    cd "$d"
    mapfile -t scripts < <(find scripts -type f) && mapfile -t lines < <(find lines -type f)
    podman run --rm --network=none -v "$d:/src:ro,z" -w /src {{ shellcheck }} --shell=bash -- "${scripts[@]}" "${lines[@]}"
    podman run --rm --network=none -v "$d:/src:ro,z" -w /src {{ shfmt }} -d -ln bash -i 4 -ci -sr -- "${scripts[@]}"
    echo "_recipes: ${#scripts[@]} scripts & ${#lines[@]} recipes of plain lines ok"

# Each action here installs just with setup-just's step, word for word, first, & runs no other just
action-just:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016 # $RUNNER_TEMP in the message stays as it is
    set -euo pipefail
    actions=$(just _actions)
    jq -se '[.[] | select(.file == "setup-just/action.yaml") | .doc.runs.steps | length] == [1]' <<< "$actions" > /dev/null || {
        echo "action-just: setup-just is not one step" >&2; exit 1
    }
    bad=$(jq -sr '(.[] | select(.file == "setup-just/action.yaml") | .doc.runs.steps[0]) as $step | .[]
        | select(.doc.runs.steps[0] != $step) | .file' <<< "$actions")
    [[ -z $bad ]] || {
        printf '%s\naction-just: these do not start with setup-just'"'"'s step\n' "$bad" >&2; exit 1
    }
    runs=$(jq -r '.file as $f | .doc.runs.steps[1:][].run // empty | split("\n")[] | "\($f): \(.)"' <<< "$actions")
    bad=$(grep -E ': (.*[[:space:];|&(])?just[[:space:]]' <<< "$runs" || true)
    [[ -z $bad ]] || {
        printf '%s\naction-just: these run a just of the job'"'"'s, not "$RUNNER_TEMP/just/just"\n' "$bad" >&2; exit 1
    }
    echo "action-just: ok"

# Each action.yaml as a line of JSON, {file, doc}
[private]
_actions:
    @podman run --rm --network=none -v "{{ justfile_directory() }}:/src:ro,z" -w /src {{ yq }} -o=json -I=0 '{"file": filename, "doc": .}' -- */action.yaml

actionlint:
    podman run --rm -v "{{ justfile_directory() }}:/src:ro,z" -w /src {{ actionlint }}

# Each image that a Containerfile here starts from has its digest: some are given signing keys. In seal/ it is the caller's
digests:
    @! grep -nE '^FROM [^ ]+[:/]' Containerfile mkosi/Containerfile setup-podman/*/Containerfile | grep -v '@sha256:[0-9a-f]\{64\}'
    @echo "digests: ok"

# The checksums beside the versions of just and act, against the checksums each release publishes: check, or write
# them after Renovate moves a version, once each download matches
[positional-arguments]
pins mode="check":
    #!/usr/bin/env bash
    set -euo pipefail
    mode=$1
    [[ $mode =~ ^(check|write)$ ]] || {
        echo "pins: MODE is check or write" >&2; exit 2
    }
    d=$(mktemp -d)
    trap 'rm -rf -- "$d"' EXIT
    # every checksum first, then one rewrite of the files: a failed download changes nothing
    prefixes=() wants=() lists=()
    # the sha256 of ASSET in URL/SUMS, to stand beside PREFIX in each FILE
    pin() {
        local url=$1 sums=$2 asset=$3 prefix=$4 want
        shift 4
        want=$(curl -fsSL --retry 3 "$url/$sums" | awk -v a="$asset" '$2 == a || $2 == "*" a { print $1 }')
        [[ $want =~ ^[0-9a-f]{64}$ ]] || {
            echo "pins: $url/$sums has no one checksum for $asset" >&2; exit 1
        }
        if [[ $mode == write ]]; then
            curl -fsSL --retry 3 -o "$d/f" "$url/$asset"
            [[ $(sha256sum "$d/f" | cut -d' ' -f1) == "$want" ]] || {
                echo "pins: $asset does not match its $sums" >&2; exit 1
            }
        fi
        prefixes+=("$prefix") wants+=("$want") lists+=("$*")
    }
    v=$(sed -n 's/^ *v=\([0-9.]*\) dir=[$]RUNNER_TEMP\/just$/\1/p' setup-just/action.yaml)
    [[ -n $v ]] || {
        echo "pins: no just version in setup-just" >&2; exit 1
    }
    mapfile -t files < <(git ls-files '*/action.yaml')
    for arch in x86_64 aarch64; do
        pin "https://github.com/casey/just/releases/download/$v" SHA256SUMS "just-$v-$arch-unknown-linux-musl.tar.gz" \
            " *$arch\) arch=$arch sum=" "${files[@]}"
    done
    a=$(sed -n 's/^act_version := "\(v[0-9.]*\)"$/\1/p' just/act.just)
    [[ -n $a ]] || {
        echo "pins: no act version in just/act.just" >&2; exit 1
    }
    pin "https://github.com/nektos/act/releases/download/$a" checksums.txt act_Linux_x86_64.tar.gz " *x86_64\) arch=x86_64 sum=" just/act.just
    pin "https://github.com/nektos/act/releases/download/$a" checksums.txt act_Linux_arm64.tar.gz " *aarch64 [|] arm64\) arch=arm64 sum=" just/act.just
    if [[ $mode == write ]]; then
        mkdir "$d/new"
        for i in "${!prefixes[@]}"; do
            for f in ${lists[$i]}; do
                [[ -f "$d/new/$f" ]] || install -D -m 0644 "$f" "$d/new/$f"
                sed -i -E "s/^(${prefixes[$i]})[^ ]*( ;;)$/\1${wants[$i]}\2/" "$d/new/$f"
            done
        done
        (cd "$d/new" && find . -type f) | while read -r f; do cat "$d/new/$f" > "$f"; done
    fi
    bad=0
    for i in "${!prefixes[@]}"; do
        for f in ${lists[$i]}; do
            # exactly one pin, and nothing more beside it than the case's end
            if [[ $(grep -cE "^${prefixes[$i]}" "$f") != 1 ]] || ! grep -qxE "${prefixes[$i]}${wants[$i]} ;;" "$f"; then
                echo "pins: $f does not pin ${wants[$i]} alone beside '${prefixes[$i]}', as its release's checksums do: run just repin" >&2
                bad=1
            fi
        done
    done
    ((bad == 0)) || exit 1
    echo "pins: just $v, act $a"

repin: (pins "write")

# Run in CI after ./checkout with its defaults: it is the run's commit & no other
test-checkout-shallow:
    test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
    test "$(git rev-parse --is-shallow-repository)" = true

# Run in CI: a second checkout of all history in the same folder drops a tag that was deleted in between
test-checkout-tags:
    #!/usr/bin/env bash
    set -euo pipefail
    t=$(mktemp -d)
    trap 'rm -rf -- "$t"' EXIT
    git init -q -b main "$t/repo"
    git -C "$t/repo" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m "feat: one"
    git -C "$t/repo" tag v1.0.0
    git -C "$t/repo" tag v9.0.0
    mkdir "$t/work"
    checkout() {
        env ACT= GITHUB_ACTIONS=true GITHUB_SERVER_URL="file://$t" GITHUB_REPOSITORY=repo GITHUB_WORKSPACE="$t/work" INPUT_REF=main \
            INPUT_FETCH_DEPTH=0 INPUT_TOKEN=none INPUT_PERSIST_CREDENTIALS=false just --justfile just/shared.just checkout > /dev/null
    }
    checkout
    git -C "$t/repo" tag -d v9.0.0 > /dev/null
    checkout
    [[ $(git -C "$t/work" tag) == v1.0.0 ]] || {
        echo "test-checkout-tags: it has the tags" "$(git -C "$t/work" tag)" >&2; exit 1
    }
    echo "test-checkout-tags: ok"

# Run in CI before setup-just: an action has put the pinned just first on the PATH
test-just-path:
    test "$(command -v just)" = "$RUNNER_TEMP/just/just"

# Run in CI after ./checkout: the token is on disk only when kept, and then works.
test-checkout persist:
    #!/usr/bin/env bash
    set -euo pipefail
    persist={{ quote(persist) }}
    if [[ "$persist" == true ]]; then
        git config --local --get-regexp extraheader > /dev/null
        git ls-remote -q origin HEAD > /dev/null
    elif git config --local --get-regexp extraheader; then
        echo "checkout: it left the token on the disk" >&2; exit 1
    fi
    [[ -z "$(git status --porcelain --ignored)" ]]
    git rev-parse --verify -q origin/main > /dev/null
    echo "checkout ok (persist=$persist)"

# Run in CI before ./free-space: notes how much room there is, & that it leaves a runner of our own alone
test-free-space-before:
    #!/usr/bin/env bash
    set -euo pipefail
    df --output=avail -B1G / | tail -n 1 > "$RUNNER_TEMP/free.before"
    if RUNNER_ENVIRONMENT=self-hosted just --justfile just/shared.just free-space; then
        echo "test-free-space-before: it ran on a runner of our own" >&2; exit 1
    fi
    [[ -d /usr/share/dotnet ]]

# Run in CI after ./free-space: there are at least 10 GB more, & the folder that other actions download into is still there
test-free-space:
    #!/usr/bin/env bash
    set -euo pipefail
    before=$(< "$RUNNER_TEMP/free.before") after=$(df --output=avail -B1G / | tail -n 1)
    echo "free-space: $before GB free before, $after GB after"
    ((after >= before + 10))
    [[ -w /opt/hostedtoolcache ]]

# Run in CI before ./setup-podman installs one: uses the runner's podman, & notes what must not change
test-podman-before:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ ! -e /usr/local/bin/podman ]]
    for _ in 1 2 3; do
        podman run --rm {{ busybox }} true
        sudo podman run --rm {{ busybox }} true
    done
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
        die() {
            echo "test-podman: $1" >&2; exit 1
        }
        ! sudo grep -q '^unpriv_bwrap ' /sys/kernel/security/apparmor/profiles || die "AppArmor still limits bwrap"
        version=$(sed -nE 's/^FROM [^:@]+:([0-9.]+)@sha256:.*/\1/p' "setup-podman/{{ major }}/Containerfile")
        [[ "$version" == "{{ major }}".* ]] || die "podman {{ major }} is pinned to '$version'"
        dir=$(mktemp -d)
        printf 'FROM %s\nRUN echo built > /built\n' {{ busybox }} > "$dir/Containerfile"
        for as in "" sudo; do
            who=${as:-rootless}
            [[ $($as podman version --format '{{{{.Client.Version}}') == "$version" ]] || die "$who: not podman $version"
            # its own runtime & helpers, not the runner's older ones
            [[ $($as podman info --format '{{{{.Host.OCIRuntime.Path}} {{{{.Host.Conmon.Path}}') == "/usr/local/bin/crun /usr/local/lib/podman/conmon" ]] ||
                die "$who: $($as podman info --format '{{{{.Host.OCIRuntime.Path}} {{{{.Host.Conmon.Path}}')"
            root=$([[ -n "$as" ]] && echo /var/lib || echo "$HOME/.local/share")/containers/storage
            [[ $($as podman info --format '{{{{.Store.GraphRoot}}') == "$root" ]] || die "$who: its storage is not $root"
            $as podman build -q -t localhost/test-podman "$dir" > /dev/null
            [[ $($as podman run --rm localhost/test-podman cat /built) == built ]] || die "$who: the image is not what was built"
            # the network, by name
            $as podman run --rm {{ busybox }} wget -q -O /dev/null https://github.com || die "$who: no network"
        done
        podman run --rm --network=none {{ busybox }} true || die "rootless: not after root's podman"
        sudo curl -fsS --unix-socket /run/podman/podman.sock http://d/v5.0.0/libpod/version | grep -qF "\"$version\"" || die "the socket is another podman's"
        # each container's cleanup ends, which a lock of the older podman's would stop
        for _ in {1..20}; do
            pgrep -f 'podman.* container cleanup' > /dev/null || break
            sleep 0.5
        done
        ! pgrep -af 'podman.* container cleanup' || die "cleanups hang"
        [[ $(< /usr/local/share/setup-podman/version) == "$version" ]] || die "the install is not marked as whole"
        [[ -z $(docker ps -aq) ]] || die "the install left a container"
        # Docker's own runc, not the image's
        [[ ! -e /usr/local/bin/runc ]] || die "there is a runc in /usr/local/bin"
        docker run --rm {{ busybox }} true || die "docker does not run"
    fi
    echo "podman ok"

# Run in CI after ./setup-podman: what test-podman-before noted has not changed
test-podman-after:
    sha256sum -c "$RUNNER_TEMP/containers.sums"
    test "$(stat -c %a /usr/local/bin)" = "$(cat "$RUNNER_TEMP/bin.mode")"

# Run in CI after ./lint: titles & ranges pass or fail as they should
test-lint:
    #!/usr/bin/env bash
    set -euo pipefail
    lint() { just --justfile "{{ justfile_directory() }}/just/shared.just" --working-directory "$PWD" lint; }
    # with ! a failure would not stop the script
    rejects() { if lint > /dev/null 2>&1; then
        echo "test-lint: accepted $1" >&2; exit 1
    fi; }
    TITLE="feat(lint): a conventional title & more" lint
    TITLE='Revert "feat(lint): a conventional title"' lint
    TITLE="Not conventional." rejects "a title that is not conventional"
    TITLE="feat: $(printf 'x%.0s' {1..100})" rejects "a title over 100 characters"
    TITLE="feat(lint): this + that" rejects "a + for and"
    TITLE="revert whatever" rejects "a title starting revert"
    TITLE="fixup! feat: x" rejects "a fixup title"
    TITLE="Merge branch x into y" rejects "a merge title"
    FROM=$(git rev-list --max-parents=0 HEAD) TO=HEAD lint
    FROM='' TITLE='' rejects "neither a title nor a range"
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
    (cd "$t/depth2" && FROM=$(git rev-parse HEAD~1) TO=HEAD lint > /dev/null)
    (cd "$t/depth2" && FROM=0000000000000000000000000000000000000000 TO=HEAD rejects "a range cut off inside")
    # a title may be 100 characters, not counting the number GitHub adds to it
    long="feat: $(printf 'x%.0s' {1..94})"
    git init -q -b main "$t/long" && git -C "$t/long" commit -q --allow-empty -m "$long (#123)"
    (cd "$t/long" && FROM=0000000000000000000000000000000000000000 lint > /dev/null)
    git -C "$t/long" commit -q --allow-empty -m "${long}x (#123)"
    (cd "$t/long" && FROM=HEAD~1 rejects "a title over 100 characters, not counting its number")
    # cut below FROM on a branch that left its line: "old work" would be linted
    git clone -q "file://$t/src" "$t/cut"
    git -C "$t/cut" fetch -q --depth 1 origin main
    (cd "$t/cut" && FROM=origin/main TO=origin/pr rejects "a range cut off below FROM")
    # a cut that is not the range's: another repository's commit fetched at depth 1
    git clone -q "file://$t/src" "$t/other"
    git init -q -b main "$t/elsewhere" && git -C "$t/elsewhere" commit -q --allow-empty -m "x" &&
        git -C "$t/elsewhere" commit -q --allow-empty -m "y"
    git -C "$t/other" fetch -q --depth 1 "file://$t/elsewhere" main
    (cd "$t/other" && FROM=origin/main~1 TO=origin/main lint > /dev/null)
    echo "test-lint: ok"

# A tiny RPM in DIR, for testing rpm-sign
test-rpm-build dir:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "{{ dir }}"
    podman run --rm --security-opt label=disable -v "$(realpath "{{ dir }}"):/out" "$(just --justfile just/shared.just _tools-image rpm)" bash -euo pipefail -c '
        printf "%s\n" "Name: rpm-sign-test" "Version: 1" "Release: 1" "Summary: test" "License: MIT" "BuildArch: noarch" \
            "%description" "test" "%files" > /tmp/t.spec
        rpmbuild -bb --define "_rpmdir /tmp/rpms" /tmp/t.spec >/dev/null 2>&1
        cp /tmp/rpms/noarch/*.rpm /out/'

# Run in CI: rpm-build packs a project's files, as they are, for both architectures, the same each time, with a
# prerelease that sorts before its release, and refuses what is no version
test-rpm-recipe:
    #!/usr/bin/env bash
    set -euo pipefail
    t=$(mktemp -d)
    trap 'rm -rf -- "$t"' EXIT
    echo docs > "$t/README"
    printf '%s\n' 'Name: tool' 'Version: %{version}' 'Release: 1' 'Summary: test' 'License: MIT' '%description' 'test' '%install' \
        'install -D -m 0755 %{dist_dir}/tool-linux-%{goarch} %{buildroot}/usr/bin/tool' \
        'install -D -m 0644 %{_sourcedir}/README %{buildroot}/usr/share/tool/README' \
        '%files' '/usr/bin/tool' '%dir /usr/share/tool' '/usr/share/tool/README' > "$t/tool.spec"
    build() { SOURCE_DATE_EPOCH=1700000000 just --justfile just/shared.just --working-directory "$t" rpm-build tool.spec "$@"; }
    for d in a b; do
        mkdir "$t/$d"
        for a in amd64 arm64; do echo "$a" > "$t/$d/tool-linux-$a"; done
        build 1.0.0-rc.1 "$t/$d"
    done
    diff -r "$t/a" "$t/b"
    podman run --rm --network=none --security-opt label=disable -v "$t/a:/a:ro" {{ fedora_image }} bash -euo pipefail -c '
        for pair in amd64:x86_64 arm64:aarch64; do
            r=/a/tool-1.0.0-rc.1-1.${pair#*:}.rpm
            [[ $(rpm -qp --nosignature --qf "%{NEVRA} %{BUILDTIME}" "$r") == "tool-1.0.0~rc.1-1.${pair#*:} 1700000000" ]]
            [[ $(rpm -qlp --nosignature "$r") == $(printf "%s\n" /usr/bin/tool /usr/share/tool /usr/share/tool/README) ]]
            mkdir "/${pair%:*}"
            rpm2archive -n < "$r" | tar -x -C "/${pair%:*}"
            [[ $(<"/${pair%:*}/usr/bin/tool") == "${pair%:*}" ]]
        done'
    if out=$(build v1.0.0 "$t/a" 2>&1); then
        echo "test-rpm-recipe: accepted v1.0.0" >&2; exit 1
    fi
    grep -q "not a version" <<< "$out"
    echo "test-rpm-recipe: ok"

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
    podman run --rm --network=none --security-opt label=disable -v "$dir/key:/out" "$(just --justfile just/shared.just _tools-image rpm-sign)" bash -euo pipefail -c '
        export HOME=$(mktemp -d)
        sq key generate --batch --own-key --without-password --profile rfc9580 --cipher-suite mldsa65-ed25519 \
            --can-sign --cannot-encrypt --cannot-authenticate --name other --expiration 1d \
            --output /out/private --rev-cert "$HOME/rev" 2>/dev/null'
    sign() { just --justfile just/shared.just rpm-sign "$@"; }
    RPM_SIGN_TEST=1 sign "$dir/rpms"
    RPM_SIGN_TEST=1 sign "$dir/rpms"
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then
            echo "test-rpm-sign: accepted $why" >&2; exit 1
        fi
        grep -q "$why" <<< "$out" || {
            echo "test-rpm-sign: refused, but not for $why: $out" >&2; exit 1
        }
    }
    refuses "test signing refused" env GITHUB_REF=refs/tags/v1.0.0 ACT= RPM_SIGN_TEST=1 just --justfile just/shared.just rpm-sign "$dir/rpms"
    refuses "is not the key of" env RPM_SIGNING_KEY="$(< "$dir/key/private")" just --justfile just/shared.just rpm-sign "$dir/other"
    refuses "RPM_SIGNING_KEY is not set" env RPM_SIGNING_KEY= just --justfile just/shared.just rpm-sign "$dir/other"
    [[ $(just --justfile just/shared.just --show rpm-sign) == *"podman run --rm --network=none "* ]] || {
        echo "test-rpm-sign: the container that has the key has the network" >&2; exit 1
    }
    echo "test-rpm-sign: ok"

# Run in CI before ./mkosi: its example's extensions, where a caller has its own
test-mkosi-prepare:
    cp -r mkosi/example/extensions .

# Run in CI: the extensions of mkosi/example, twice for the same bytes, merged & tested, unsigned & signed, published to a
# registry here & fetched as a machine does. Then what must be refused. It asks for root, to merge them in a container
test-mkosi:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016 # what an extension's own scripts hold, which they fill in
    set -euo pipefail
    dir=$(mktemp -d) registry=mkosi-test-registry-$$ base=localhost/mkosi-test-base:$$
    trap 'podman rm -f "$registry" > /dev/null 2>&1 || true; podman rmi -f "$base" > /dev/null 2>&1 || true; rm -rf -- "$dir"' EXIT
    fail() {
        echo "test-mkosi: $*" >&2; exit 1
    }
    cp -r mkosi/example/extensions "$dir"
    ext() { just --justfile mkosi/justfile --working-directory "$dir" "$@"; }
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then fail "accepted: $why"; fi
        grep -qF -- "$why" <<< "$out" || fail "refused, but not for: $why: $out"
        echo "ok   refused: $why"
    }
    case $(uname -m) in x86_64) arch=x86-64 ;; aarch64) arch=arm64 ;; esac
    [[ $arch == arm64 ]] && other=x86-64 || other=arm64
    bytes() { (cd "$dir/output" && sha256sum ./*/*.raw); }

    ext each build test
    first=$(bytes)
    ext each build test
    [[ $(bytes) == "$first" ]] || fail "the second build is not the same bytes"
    podman run -d --rm --name "$registry" -p 127.0.0.1::5000 {{ registry_image }} > /dev/null
    repo=localhost:$(podman port "$registry" 5000 | cut -d: -f2)/test
    export EXT_REGISTRY=$repo
    for ((i = 0; i < 30; i++)); do
        curl -fs "http://${repo%/*}/v2/" > /dev/null && break
        sleep 1
    done
    ext keygen
    ext each publish
    [[ $(ext each publish | grep -c 'is this image already') == 2 ]] || fail "it published the same image again"
    ext each test # signed by now
    mkdir "$dir/r" && printf 'docker:\n  %s:\n    use-sigstore-attachments: true\n' "$repo" > "$dir/r/r.yaml"
    jq -n --arg repo "$repo" --arg key "$dir/keys/registry.pub" '{default: [{type: "reject"}], transports: {docker: {($repo): [
        {type: "sigstoreSigned", keyPath: $key, signedIdentity: {type: "matchRepository"}}]}}}' > "$dir/policy"
    skopeo --policy "$dir/policy" --registries.d "$dir/r" copy -q --src-tls-verify=false "docker://$repo/hello:45-$arch" "dir:$dir/fetched"
    cmp "$dir/fetched/$(jq -r '.layers[0].digest | ltrimstr("sha256:")' "$dir/fetched/manifest.json")" "$dir/output/hello-$arch/hello.raw"
    echo "ok   published, & fetched as a machine does"
    ext show hello > "$dir/shown"
    if grep -E ' /(etc|usr/lib/.build-id|usr/bin/bash$|usr/lib/sysimage|usr/share/rpm)' "$dir/shown"; then fail "hello has the above, of the OS"; fi
    # signed with a key that is no longer the one here
    mv "$dir/keys" "$dir/old-keys" && ext keygen
    refuses "it is signed already, but not with this key" ext publish hello
    refuses "it doesn't merge, though its certificate is trusted" ext test hello # as on a machine that trusts another
    touch "$dir/output/hello-$arch/tested"
    refuses "ignature" skopeo --policy "$dir/policy" --registries.d "$dir/r" copy -q --src-tls-verify=false "docker://$repo/hello:45-$arch" "dir:$dir/other"
    rm -r "$dir/keys" && mv "$dir/old-keys" "$dir/keys"
    # one byte in the middle of its files
    cp "$dir/output/hello-$arch/hello.raw" "$dir/good.raw"
    at=$(($(sfdisk -qlo Start "$dir/good.raw" | sed -n 2p) * 512 + 4096))
    printf '\xa5' | dd of="$dir/output/hello-$arch/hello.raw" bs=1 seek=$at conv=notrunc status=none
    refuses "it is damaged" ext publish hello
    cp "$dir/good.raw" "$dir/output/hello-$arch/hello.raw"

    # a new extension, $1, whose mkosi.conf is $2
    new() { mkdir -p "$dir/extensions/$1/mkosi.extra" && printf '%s\n' "$2" > "$dir/extensions/$1/mkosi.conf"; }
    new misspelt $'[Content]\nPakages=figlet'
    refuses "Pakages" ext build misspelt
    new section $'[Contents]\nPackages=figlet'
    refuses "[Contents] is no section of mkosi" ext build section
    new included ""
    printf '[Contents]\nPackages=figlet\n' > "$dir/extensions/part.conf"
    refuses "../part.conf:1:[Contents] is no section of mkosi" ext build included
    rm "$dir/extensions/part.conf"
    new environment $'[Build]\nEnvironment=KERNAL=yes'
    refuses "nothing uses KERNAL" ext build environment
    new kernel-no $'[Build]\nEnvironment=KERNEL=no'
    refuses "KERNEL= can only be yes" ext build kernel-no
    new place ""
    mkdir "$dir/extensions/place/usr"
    refuses "usr: nothing looks here" ext build place
    new folder ""
    mv "$dir/extensions/folder/mkosi.extra" "$dir/extensions/folder/mkosi.exra"
    refuses "mkosi.exra: mkosi has no file of that name" ext build folder
    new confext-packages $'[Output]\nFormat=confext\n[Content]\nPackages=figlet'
    refuses "a confext only has files in /etc" ext build confext-packages
    refuses "packages & a kernel are for one architecture: build this on $other" ext build hello "$other"
    refuses "a name is lowercase letters, digits & dashes, not: ../x" ext build ../x
    new there $'[Content]\nPackages=bash'
    refuses "the OS has all of these packages already" ext build there
    new alternatives $'[Content]\nPackages=whois'
    refuses "these programs are links to /etc/alternatives, which a sysext can't bring" ext build alternatives
    new empty ""
    refuses "it holds no files" ext build empty
    new caps $'[Content]\nPackages=mtr'
    refuses "an extension can't give file capabilities, which these need: /usr/bin/mtr-packet" ext build caps
    new modules $'[Content]\nPackages=swtpm-selinux'
    refuses "an extension can't load SELinux modules" ext build modules
    new modules-too $'[Content]\nPackages=waydroid-selinux' # keeps its module in another folder
    refuses "an extension can't load SELinux modules" ext build modules-too
    # as if a package had replaced one of the OS: its database has lost one
    new replaced $'[Content]\nPackages=figlet'
    install -m 0755 /dev/stdin "$dir/extensions/replaced/mkosi.prepare" <<< $'#!/bin/bash\nrpm --root "$BUILDROOT" -e --nodeps --justdb tzdata'
    refuses "the packages replace these of the OS, which an extension can't: tzdata" ext build replaced
    new trust ""
    install -D -m 0644 /dev/null "$dir/extensions/trust/mkosi.extra/usr/lib/verity.d/mine.crt"
    refuses "these would change what the machine is, or trusts: /usr/lib/verity.d" ext build trust
    # all others of that kind, in one go
    new trust-too $'[Output]\nFormat=confext'
    trust=(os-release verity.d/mine.crt systemd/{sysext,confext,system}.conf systemd/{sysext,confext,system}.conf.d/mine.conf
        systemd/system/{service,socket,systemd-.service,systemd-.socket}.d/mine.conf systemd/system/systemd-{sysext,confext}{,-,-initrd,-sysroot,@}.service.d/mine.conf
        systemd/system/systemd-confext.service systemd/system/systemd-sysext.socket.d/mine.conf
        systemd/system/systemd-sysupdate-notify-sysext{@.service,.socket,@.service.d/mine.conf,.socket.d/mine.conf,-.service.d/mine.conf}
        systemd/system/systemd-sysupdate{,-notify}-.{service,socket}.d/mine.conf)
    for f in "${trust[@]}"; do install -D -m 0644 /dev/null "$dir/extensions/trust-too/mkosi.extra/etc/$f"; done
    if out=$(ext build trust-too 2>&1); then fail "accepted what changes what a machine trusts"; fi
    for f in "${trust[@]}"; do grep -qF " /etc/${f%/mine.*} " <<< "$out " || fail "it doesn't refuse /etc/$f: $out"; done
    echo "ok   refused: all ${#trust[@]} files that would change what a machine trusts or merges"
    new etc ""
    install -D -m 0644 /dev/null "$dir/extensions/etc/mkosi.extra/etc/mine.conf"
    refuses "a sysext only has files in: usr opt. But mkosi.extra has: etc" ext build etc
    new usr $'[Output]\nFormat=confext'
    install -D -m 0644 /dev/null "$dir/extensions/usr/mkosi.extra/usr/share/mine"
    refuses "a confext only has files in: etc. But mkosi.extra has: usr" ext build usr
    new tab ""
    install -D -m 0644 /dev/null "$dir/extensions/tab/mkosi.extra/usr/share/a"$'\t'"b"
    refuses "names with control characters are refused" ext build tab
    new release ""
    install -D -m 0644 /dev/null "$dir/extensions/release/mkosi.extra/usr/lib/extension-release.d/extension-release.another"
    install -D -m 0644 /dev/null "$dir/extensions/release/mkosi.extra/usr/share/mine"
    refuses "an extension only has an extension-release of its own name, release" ext build release
    # a confext with a unit, which says what the machine must be & what to start. mkosi adds the rest
    new unit $'[Output]\nFormat=confext'
    install -D -m 0644 /dev/stdin "$dir/extensions/unit/mkosi.extra/etc/systemd/system/mine.service" <<< $'[Service]\nExecStart=true'
    install -D -m 0644 /dev/null "$dir/extensions/unit/mkosi.extra/etc/mine/with a space"
    install -D -m 0644 /dev/stdin "$dir/extensions/unit/mkosi.extra/etc/extension-release.d/extension-release.unit" <<< $'ID=fedora\nVERSION_ID=45\nEXTENSION_RESTART_UNITS=mine.service'
    ext build unit
    ext show unit > "$dir/shown"
    for l in ID=fedora VERSION_ID=45 CONFEXT_SCOPE=system EXTENSION_RELOAD_MANAGER=1 EXTENSION_RESTART_UNITS=mine.service; do
        grep -qx "$l" "$dir/shown" || fail "its extension-release has no $l: $(< "$dir/shown")"
    done
    grep -q ' /etc/mine/with a space$' "$dir/shown" || fail "it lost a file with spaces in its name: $(< "$dir/shown")"
    # the mark that lets the file have another name than the extension
    grep -aqF extension-release.strict "$dir/output/unit-$arch/unit.raw" || fail "its extension-release isn't marked as one for any file name"
    new patched $'[Content]\nPackages=figlet'
    install -D -m 0644 /dev/stdin "$dir/extensions/patched/patches/old.patch" <<< $'--- a/usr/bin/figlist\n+++ b/usr/bin/figlist\n@@ -1 +1 @@\n-not there\n+new'
    refuses "old.patch doesn't fit any more" ext build patched
    # an extension with packages, & a shared file that the OS has too
    new lost $'[Content]\nPackages=figlet\nExtraTrees=../shared'
    install -D -m 0644 /dev/null "$dir/extensions/shared/usr/share/licenses/bash/COPYING"
    refuses "these files of ExtraTrees= or mkosi.build are missing. mkosi leaves out one that the OS has too, so put it in mkosi.extra instead: /usr/share/licenses/bash/COPYING" ext build lost
    # & what its mkosi.build makes: a file that the OS has too, or a pipe, which mkosi would wait for
    built() { new "$1" $'[Content]\nPackages=figlet' && printf '#!/bin/bash\ncd "$DESTDIR"\n%s\n' "$2" | install -m 0755 /dev/stdin "$dir/extensions/$1/mkosi.build"; }
    built lost-too 'install -D -m 0644 /dev/null usr/share/licenses/bash/COPYING'
    refuses "mkosi leaves out one that the OS has too, so put it in mkosi.extra instead: /usr/share/licenses/bash/COPYING" ext build lost-too
    built pipe 'mkdir -p usr/share && mkfifo usr/share/pipe'
    refuses "mkosi.build made these, which are no files, folders or links: ./usr/share/pipe" ext build pipe
    built left 'install -D -m 0644 /dev/null etc/mine.conf'
    ext build left > "$dir/log"
    [[ $(grep -c "note: left out of what mkosi.build made.* /etc/mine.conf" "$dir/log") == 2 ]] || fail "it doesn't say, & again at the end, that /etc/mine.conf is left out: $(< "$dir/log")"
    if grep -aqF overlay.origin "$dir/output/left-$arch/left.raw"; then fail "the marks of the overlay are in the image"; fi
    new setuid $'[Build]\nEnvironment=SETUID=/usr/bin/mine'
    install -D -m 0755 /dev/null "$dir/extensions/setuid/mkosi.extra/usr/bin/mine"
    refuses "SETUID names /usr/bin/mine, which isn't there, or isn't setuid" ext build setuid
    built setuid-too 'for f in kept not; do install -D -m 4755 /dev/null usr/bin/$f; done; install -m 2755 /dev/null usr/bin/group'
    printf '[Build]\nEnvironment=SETUID=/usr/bin/kept\n' >> "$dir/extensions/setuid-too/mkosi.conf"
    ext build setuid-too
    ext show setuid-too > "$dir/shown"
    for l in '-rwsr-xr-x .*/kept' '-rwxr-xr-x .*/not' '-rwxr-xr-x .*/group'; do
        grep -qx -- "$l" "$dir/shown" || fail "only /usr/bin/kept may be setuid: $(grep /usr/bin/ "$dir/shown")"
    done
    rm "$dir/output/hello-$arch/tested"
    refuses "it hasn't passed its test since it was built" ext publish hello
    # the version is the one that was built, though publish isn't told of it
    EXT_VERSION=2.0 ext build hello
    touch "$dir/output/hello-$arch/tested"
    ext publish hello
    [[ $(skopeo inspect --raw --tls-verify=false "docker://$repo/hello:45-$arch" | jq -r '.annotations["org.opencontainers.image.version"]') == 2.0 ]] || fail "it isn't published as the version 2.0"

    # for one kernel, that of an OS image which is only here. Another extension on it doesn't get that kernel's version
    printf '[Build]\nEnvironment=KERNEL=yes\n' >> "$dir/extensions/hello/mkosi.conf"
    refuses "must have its kernel's version as SYSEXT_LEVEL" ext build hello
    printf 'FROM %s\nRUN echo "SYSEXT_LEVEL=$(ls /usr/lib/modules)" >> /usr/lib/os-release\n' "$(sed -n 's/.*BASE=//p' mkosi/example/extensions/mkosi.conf)" | podman build -q -t "$base" - > /dev/null
    export EXT_BASE=$base
    # which is also the BASE that a mkosi.build sees
    built base "[[ \$BASE == $base ]]"
    ext build base
    ext build hello
    ext show hello > "$dir/shown"
    kernel=$(podman run --rm "$base" ls /usr/lib/modules)
    grep -qx "SYSEXT_LEVEL=$kernel" "$dir/shown" && [[ -e $dir/output/hello-$arch/hello-$kernel.raw ]] || fail "it isn't for the kernel $kernel: $(< "$dir/shown")"
    cp mkosi/example/extensions/hello/mkosi.conf "$dir/extensions/hello/"
    ext build hello
    if ext show hello | grep SYSEXT_LEVEL; then fail "an extension that is for any kernel has a SYSEXT_LEVEL"; fi
    echo "test-mkosi: ok"

# Run in CI: a published image is split into layers again, & one that gets too few layers is left as it was
test-chunk:
    #!/usr/bin/env bash
    set -euo pipefail
    image=localhost/actions-test-chunk:$$
    trap 'podman rmi -f "$image" > /dev/null 2>&1 || true' EXIT
    fail() {
        echo "test-chunk: $*" >&2; exit 1
    }
    just _unsealed-image "$image"
    id() { podman image inspect --format '{{{{.Id}}' "$image"; }
    chunk() { env IMAGE="$image" "$@" just --justfile just/shared.just --working-directory . chunk; }
    first=$(id)
    if out=$(chunk MIN_LAYERS=1000 2>&1); then fail "accepted fewer layers than asked for"; fi
    grep -q "chunk: only [0-9]* layers" <<< "$out" || fail "refused for something else: $out"
    [[ $(id) == "$first" ]] || fail "a failed run changed the image"
    chunk
    [[ $(id) != "$first" ]] || fail "the image is the same"
    podman run --rm --network=none "$image" bash -euo pipefail -c '
        [[ $(getcap /usr/share/test/file) == *cap_net_raw=ep && $(stat -c "%a %U" /usr/share/test/file) == "640 daemon" && $(readlink /usr/share/test/link) == file ]]
        (( $(date +%s) - $(stat -c %Y /usr) < 600 ))' || fail "the files are not as they were, or /usr is old"
    [[ $(podman image inspect "$image" | jq -r '.[0].Labels["containers.bootc"]') == 1 ]] || fail "the label is gone"
    echo "test-chunk: ok"

# Run in CI: an image is sealed, strict or not & signed or not. Then what must be refused, & no key may be in the image. Last, seal/example
test-seal:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(mktemp -d) image=localhost/actions-test-seal:$$
    trap 'podman rmi -f "$image" "$image"-{signed,changed,loose,example} > /dev/null 2>&1 || true; rm -rf -- "$dir"' EXIT
    fail() {
        echo "test-seal: $*" >&2; exit 1
    }
    refuses() {
        local why=$1 out; shift
        if out=$(env "$@" 2>&1); then fail "accepted: $why"; fi
        grep -qF -- "$why" <<< "$out" || fail "refused, but not for: $why: $out"
        echo "ok   refused: $why"
    }
    just _unsealed-image "$image"
    for k in a b; do
        openssl req -new -x509 -newkey rsa:2048 -nodes -keyout "$dir/$k.key" -out "$dir/$k.crt" -days 1 -subj "/CN=seal test $k" 2> /dev/null
        openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$dir/pcr-$k.key" 2> /dev/null
        openssl pkey -in "$dir/pcr-$k.key" -pubout -out "$dir/pcr-$k.pub"
    done
    key=$(< "$dir/a.key") pcr=$(< "$dir/pcr-a.key")
    run=(just --justfile just/shared.just --working-directory .)
    signed=(SECUREBOOT_KEY="$key" SECUREBOOT_CERT="$dir/a.crt" PCR_KEY="$pcr" PCR_PUBLIC_KEY="$dir/pcr-a.pub")

    mkdir "$dir/tmp"
    env TMPDIR="$dir/tmp" IMAGE="$image" OUT="$image-signed" "${signed[@]}" "${run[@]}" seal 2>&1 | tee "$dir/log"
    refuses "this image has a UKI already" IMAGE="$image-signed" OUT="$image-changed" "${run[@]}" seal
    refuses "is not signed for this certificate" IMAGE="$image-signed" SECUREBOOT_CERT="$dir/b.crt" "${run[@]}" seal-check
    refuses "another public key for PCR 11" IMAGE="$image-signed" PCR_PUBLIC_KEY="$dir/pcr-b.pub" "${run[@]}" seal-check
    refuses "SECUREBOOT_KEY is not the key of" IMAGE="$image" OUT="$image-changed" "${signed[@]}" SECUREBOOT_CERT="$dir/b.crt" "${run[@]}" seal
    refuses "PCR_KEY is not the key of" IMAGE="$image" OUT="$image-changed" "${signed[@]}" PCR_PUBLIC_KEY="$dir/pcr-b.pub" "${run[@]}" seal
    refuses "SECUREBOOT_KEY & SECUREBOOT_CERT go together" IMAGE="$image" OUT="$image-changed" SECUREBOOT_KEY="$key" "${run[@]}" seal
    refuses "ALLOW_MISSING_VERITY is 1 or empty" IMAGE="$image" OUT="$image-changed" ALLOW_MISSING_VERITY=false "${run[@]}" seal
    podman build -q -t "$image-changed" - > /dev/null <<< "FROM $image-signed"$'\nRUN echo more >> /usr/share/test/file'
    refuses "the files have the digest" IMAGE="$image-changed" "${run[@]}" seal-check

    # One line of each key, looked for in every layer, the config & history, & in what the build printed & left behind. The public key, which has
    # to be in the UKI, shows that this finds one
    podman save -q -o "$dir/image.tar" "$image-signed"
    podman history --no-trunc "$image-signed" > "$dir/history"
    grep -qaF "$(sed -n 2p "$dir/pcr-a.pub")" "$dir/image.tar" || fail "the search for keys finds nothing"
    for k in a pcr-a; do
        if grep -rlaF "$(sed -n 2p "$dir/$k.key")" "$dir/"{image.tar,history,log,tmp}; then fail "$k.key is in the file above"; fi
    done
    rm "$dir/image.tar"
    echo "ok   no key in the image, the log or the temporary folder"

    env IMAGE="$image" OUT="$image-loose" ALLOW_MISSING_VERITY=1 "${run[@]}" seal
    refuses "not strict" IMAGE="$image-loose" "${run[@]}" seal-check
    refuses "is not signed for this certificate" IMAGE="$image-loose" ALLOW_MISSING_VERITY=1 SECUREBOOT_CERT="$dir/a.crt" "${run[@]}" seal-check

    podman build --security-opt label=disable --secret "id=key,src=$dir/a.key" --secret "id=cert,src=$dir/a.crt" -t "$image-example" seal/example
    env IMAGE="$image-example" ALLOW_MISSING_VERITY=1 SECUREBOOT_CERT="$dir/a.crt" "${run[@]}" seal-check
    podman run --rm --network=none "$image-example" bash -c 'rpm -q htop && ! rpm -q systemd-ukify'
    echo "test-seal: ok"

# The image the two tests above & CI start from, as NAME: a published one without its UKI, & with a file that has a capability & an owner
_unsealed-image name:
    #!/usr/bin/env bash
    set -euo pipefail
    podman build -q -t "{{ name }}" - > /dev/null << 'CONTAINERFILE'
    FROM ghcr.io/defrostediceman/novatron/fedora/server:45
    RUN rm -rf /boot/EFI && mkdir /usr/share/test && cd /usr/share/test && echo test > file && ln -s file link && \
        chown daemon file && chmod 640 file && setcap cap_net_raw=ep file
    CONTAINERFILE

# Run in CI: module-sign signs a module of Fedora's kernel, from the base image, again with only its new signature,
# which the certificate verifies; it refuses a compressed module & a key not the certificate's
test-module:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(mktemp -d)
    trap 'podman unshare rm -rf -- "$dir"' EXIT
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then
            echo "test-module: accepted $why" >&2; exit 1
        fi
        grep -q -- "$why" <<< "$out" || {
            echo "test-module: refused, but not for $why: $out" >&2; exit 1
        }
    }
    sign() { just --justfile just/shared.just --working-directory . module-sign "$@"; }
    image=$(just --justfile just/shared.just _tools-image module-sign)
    base=ghcr.io/defrostediceman/fedora-bootc:45
    podman pull -q "$base" > /dev/null
    mkdir -p "$dir/packed" "$dir/fedora/usr/lib/modules/test" "$dir/mine/usr/lib/modules/test" "$dir/unsigned/usr/lib/modules/test"
    podman run --rm --security-opt label=disable -v "$dir:/d" "$base" bash -euo pipefail -c '
        m=$(find /usr/lib/modules/*/kernel/drivers/net -name "dummy.ko.xz" | head -1)
        cp "$m" /d/packed/
        xz -dc "$m" > /d/fedora/usr/lib/modules/test/dummy.ko'
    cp "$dir/fedora/usr/lib/modules/test/dummy.ko" "$dir/mine/usr/lib/modules/test/"
    # one unsigned, as a build of its own makes it
    podman run --rm --network=none --security-opt label=disable -v "$dir:/d" "$image" bash -euo pipefail -c '
        {{ _module_sigtail }}
        f=/d/fedora/usr/lib/modules/test/dummy.ko
        n=$(sigtail "$f")
        [[ -n $n ]] || { echo "test-module: Fedora'"'"'s module is not signed" >&2; exit 1; }
        head -c $(( $(stat -c %s "$f") - n - 40 )) "$f" > /d/unsigned/usr/lib/modules/test/dummy.ko'
    refuses "compressed modules" env MODULE_SIGN_TEST=1 just --justfile just/shared.just --working-directory . module-sign "$dir/packed"
    mkdir "$dir/none"
    refuses "no kernel modules" env MODULE_SIGN_TEST=1 just --justfile just/shared.just --working-directory . module-sign "$dir/none"
    openssl req -new -x509 -newkey rsa:2048 -nodes -keyout "$dir/a.key" -outform DER -out "$dir/a.der" -days 1 -subj "/CN=module test a" 2> /dev/null
    openssl req -new -x509 -newkey rsa:2048 -nodes -keyout "$dir/b.key" -out "$dir/b.pem" -days 1 -subj "/CN=module test b" 2> /dev/null
    refuses "is not the key of the certificate" env MODULE_SIGNING_KEY="$(< "$dir/b.key")" MODULE_CERT="$dir/a.der" just --justfile just/shared.just --working-directory . module-sign "$dir/mine"
    refuses "MODULE_SIGNING_KEY is not set" env MODULE_SIGNING_KEY= MODULE_CERT="$dir/a.der" just --justfile just/shared.just --working-directory . module-sign "$dir/mine"
    refuses "test signing refused" env MODULE_SIGN_TEST=1 GITHUB_REF=refs/tags/v1.0.0 ACT=true just --justfile just/shared.just --working-directory . module-sign "$dir/mine"
    # Fedora's signature replaced by a DER certificate's key, then by a PEM one's, & again by a key made for the run
    env MODULE_SIGNING_KEY="$(< "$dir/a.key")" MODULE_CERT="$dir/a.der" just --justfile just/shared.just --working-directory . module-sign "$dir/mine"
    env MODULE_SIGNING_KEY="$(< "$dir/b.key")" MODULE_CERT="$dir/b.pem" just --justfile just/shared.just --working-directory . module-sign "$dir/mine"
    a=$(stat -c %s "$dir/mine/usr/lib/modules/test/dummy.ko")
    env MODULE_SIGNING_KEY="$(< "$dir/b.key")" MODULE_CERT="$dir/b.pem" just --justfile just/shared.just --working-directory . module-sign "$dir/mine" > /dev/null
    [[ $(stat -c %s "$dir/mine/usr/lib/modules/test/dummy.ko") == "$a" ]] || {
        echo "test-module: a second signing added a signature" >&2; exit 1
    }
    # as the kernel reads it: the same module_signature as Fedora's, & what the signature covers is the module
    podman run --rm --network=none --security-opt label=disable -v "$dir:/d:ro" "$image" bash -euo pipefail -c '
        {{ _module_sigtail }}
        f=/d/mine/usr/lib/modules/test/dummy.ko g=/d/fedora/usr/lib/modules/test/dummy.ko u=/d/unsigned/usr/lib/modules/test/dummy.ko
        [[ $(tail -c 40 "$f" | head -c 8 | od -An -tx1) == $(tail -c 40 "$g" | head -c 8 | od -An -tx1) ]] \
            || { echo "test-module: not the module_signature of Fedora'"'"'s modules" >&2; exit 1; }
        n=$(sigtail "$f") size=$(stat -c %s "$f")
        cmp <(head -c $(( size - n - 40 )) "$f") "$u"
        head -c $(( size - 40 )) "$f" | tail -c "$n" > /tmp/sig
        openssl x509 -in /d/b.pem -out /tmp/b.pem
        openssl cms -verify -binary -inform DER -in /tmp/sig -content "$u" -certfile /tmp/b.pem -nointern -noverify -purpose any -out /dev/null
        if openssl cms -verify -binary -inform DER -in /tmp/sig -content "$u" -certfile <(openssl x509 -inform DER -in /d/a.der) \
            -nointern -noverify -purpose any -out /dev/null 2>/dev/null; then echo "test-module: verified by another certificate" >&2; exit 1; fi'
    echo "test-module: ok"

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
    die() {
        echo "test-release-tag: $1" >&2; exit 1
    }
    is() { [[ "$2" == "$3" ]] || die "$1: '$2', not '$3'"; }
    commit() { git -C "$t/repo" commit -q --allow-empty -m "$1"; }
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then die "accepted: $why"; fi
        grep -qF -- "$why" <<< "$out" || die "refused, but not for '$why': $out"
    }
    # the version after a release at $1 & the messages after it
    next() {
        local from=$1; shift
        rm -rf "$t/repo"
        git init -q -b main "$t/repo"
        mkdir -p "$t/repo/.github/workflows"
        touch "$t/repo/.github/workflows/release.yaml"
        git -C "$t/repo" add .github
        commit "feat: start"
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
    is "a prerelease is not counted from" "$(
        next v1.2.3 'feat: a'
        git -C "$t/repo" tag -a -m x v1.3.0-rc.1
        commit 'fix: b'
        shared release-next
    )" $'v1.3.0\nv1.3.0'
    refuses "for a first release, give a floor" next ""
    is "a first release" "$(FLOOR=v0.0.0 next "")" v0.1.0
    is "a floor above the last release" "$(FLOOR=v2.0.0 next v1.2.3 'fix: a')" v2.0.1
    is "a floor below it" "$(FLOOR=v1.0.0 next v1.2.3 'fix: a')" v1.2.4
    is "a floor below it, by version" "$(FLOOR=v1.9.0 next v1.10.0 'fix: a')" v1.10.1
    next v1.3.0 'feat: a' > /dev/null
    git -C "$t/repo" checkout -q -b hotfix HEAD~1
    commit 'fix: b'
    git -C "$t/repo" tag -a -m v1.2.4 v1.2.4
    git -C "$t/repo" checkout -q main
    git -C "$t/repo" merge -q --no-edit hotfix
    is "a lower release merged in" "$(shared release-next)" v1.4.0
    next v1.2.3 'fix: a' 'fix: b' > /dev/null
    rm -f "$t/repo/.git/objects/$(git -C "$t/repo" rev-parse HEAD~1 | sed 's|^..|&/|')"
    if shared release-next > /dev/null 2>&1; then die "a broken history was read as nothing to release"; fi
    refuses "is not vMAJOR.MINOR.PATCH" env FLOOR=1.0 {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-next
    next v1.2.3 'fix: a' 'fix: b' > /dev/null
    git clone -q --depth 1 "file://$t/repo" "$t/shallow"
    refuses "the history is cut off" {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/shallow" release-next
    for tag in v1.2.3 v1.2.3-rc.1 v0.0.0-x-y.0; do shared release-check-tag "$tag"; done
    for tag in 1.2.3 v1.2 v01.2.3 v1.2.3-01 v1.2.3- 'v1.2.3+b' 'v1.2.3;id'; do refuses "is not vMAJOR.MINOR.PATCH" shared release-check-tag "$tag"; done

    # gh, as far as these recipes use it: it keeps what it is asked, & makes the tag in the repository
    mkdir "$t/bin"
    cat > "$t/bin/gh" << 'SH'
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
    echo '[{"status":"completed"}]' > "$t/runs"
    echo v1.2.3 > "$t/released"
    started() { grep -c '^workflow run' "$t/calls" || true; }
    tag() {
        : > "$t/calls"
        : > "$t/output"
        git -C "$t/repo" update-ref refs/remotes/origin/main main
        GITHUB_REF=refs/heads/main GITHUB_SHA=$(git -C "$t/repo" rev-parse HEAD) WORKFLOW=${1-release.yaml} shared release-tag
    }
    next v1.2.3 'feat: a' > /dev/null
    tag
    is "a new tag" "$(< "$t/output")" tag=v1.3.0
    is "its type" "$(git -C "$t/repo" cat-file -t v1.3.0)" tag
    is "its commit" "$(git -C "$t/repo" rev-parse 'v1.3.0^{commit}')" "$(git -C "$t/repo" rev-parse HEAD)"
    grep -qx 'workflow run release.yaml --repo o/r --ref v1.3.0' "$t/calls" || die "the release was not started"
    tag
    is "run again, with no release: started" "$(started)" 1
    echo '[{"status":"completed"},{"status":"queued"}]' > "$t/runs"
    tag
    is "run again, while it is released: started" "$(started)" 0
    echo '[]' > "$t/runs"
    echo v1.3.0 > "$t/released"
    tag
    is "run again, released: started" "$(started)" 0
    : > "$t/released"
    echo v1.3.0 > "$t/drafts"
    tag
    is "run again, a draft left: started" "$(started)" 1
    rm "$t/drafts"
    touch "$t/down"
    refuses "looking for the release of v1.3.0: HTTP 502" tag
    is "run again, GitHub failing: started" "$(started)" 0
    rm "$t/down"
    for other in v2 v1.2.9 v1.4.0-rc.1; do git -C "$t/repo" tag -a -m x "$other"; done
    tag
    is "several tags here: the highest final release" "$(< "$t/output")" tag=v1.3.0
    git -C "$t/repo" tag -d v2 v1.2.9 v1.4.0-rc.1 > /dev/null
    tag ""
    is "a tag here, only tagging" "$(< "$t/output") $(< "$t/calls")" "tag=v1.3.0 "
    commit 'docs: b'
    tag
    is "nothing to release: output" "$(< "$t/output")" ""
    is "nothing to release: calls" "$(< "$t/calls")" ""
    commit 'fix: b'
    commit 'fix: c'
    tag ""
    is "only tagged" "$(< "$t/output")" tag=v1.3.1
    is "only tagged: started" "$(started)" 0
    git -C "$t/repo" checkout -q --detach HEAD~1
    tag
    is "an older push run again: calls" "$(< "$t/calls")" ""
    is "an older push run again: output" "$(< "$t/output")" ""
    git -C "$t/repo" checkout -q main
    commit 'fix: d'
    # a higher release on a branch that is not main's counts for nothing
    git -C "$t/repo" checkout -q -b other
    commit 'feat: e'
    git -C "$t/repo" tag -a -m v5.0.0 v5.0.0
    git -C "$t/repo" checkout -q main
    tag ""
    is "a release on another branch" "$(< "$t/output")" tag=v1.3.2
    git -C "$t/repo" tag -d v5.0.0 v1.3.2 > /dev/null
    refuses "only main is released" env GITHUB_REF=refs/heads/x GITHUB_SHA=x {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-tag
    refuses "is checked out, not the" env GITHUB_REF=refs/heads/main GITHUB_SHA=x {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-tag
    refuses "there is no .github/workflows/release.yml here" env GITHUB_REF=refs/heads/main WORKFLOW=release.yml {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-tag
    refuses "is no workflow file's name" env WORKFLOW=--repo=x {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" release-tag
    : > "$t/calls"
    ACT=true shared release-tag | grep -qx 'release-tag: under act: would release v1.3.2' || die "under act"
    is "under act: calls" "$(< "$t/calls")" ""

    git -C "$t/repo" update-ref refs/remotes/origin/main main
    verify() { GITHUB_REF=refs/$1 GITHUB_SHA=$(git -C "$t/repo" rev-parse "${2:-$1}^{commit}") shared verify-tag; }
    : > "$t/output"
    verify tags/v1.3.0
    is "a verified tag" "$(< "$t/output")" "tag=v1.3.0"$'\n'"commit=$(git -C "$t/repo" rev-parse 'v1.3.0^{commit}')"
    refuses "not on a tag" verify heads/main
    refuses "does not name" verify tags/v1.3.0 heads/main
    touch "$t/down"
    refuses "HTTP 502" verify tags/v1.3.0
    rm "$t/down"
    git -C "$t/repo" update-ref refs/tags/v1.5.0 "$(git -C "$t/repo" rev-parse refs/tags/v1.3.0)"
    refuses "does not name" verify tags/v1.5.0
    git -C "$t/repo" tag -a -m v1.6.0 v1.6.0 'HEAD^{tree}'
    refuses "does not name" env GITHUB_REF=refs/tags/v1.6.0 GITHUB_SHA="$(git -C "$t/repo" rev-parse 'HEAD^{tree}')" \
        {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/repo" verify-tag
    git -C "$t/repo" tag v1.4.0
    refuses "is not an annotated tag" verify tags/v1.4.0
    git -C "$t/repo" tag -a -m x vnext
    refuses "is not vMAJOR.MINOR.PATCH" verify tags/vnext
    git -C "$t/repo" checkout -q -b side
    commit 'feat: e'
    git -C "$t/repo" tag -a -m v2.0.0 v2.0.0
    refuses "is not on main" verify tags/v2.0.0
    # a tag named as the branch is found before it
    git -C "$t/repo" tag -a -m x origin/main
    refuses "is not on main" verify tags/v2.0.0
    git -C "$t/repo" tag -d origin/main > /dev/null
    git -C "$t/repo" update-ref -d refs/remotes/origin/main
    refuses "fetch-depth 0" verify tags/v1.3.0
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
    die() {
        echo "test-release-files: $1" >&2; exit 1
    }
    is() { [[ "$2" == "$3" ]] || die "$1: '$2', not '$3'"; }
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then die "accepted: $why"; fi
        grep -qF -- "$why" <<< "$out" || die "refused, but not for '$why': $out"
    }
    git init -q -b main "$t/repo"
    commit() { git -C "$t/repo" commit -q --allow-empty -m "$1"; }
    tag() { git -C "$t/repo" tag -a -m "$1" "$1"; }

    # handed from the build to the signing job
    fresh() {
        rm -rf "$t/d"
        mkdir "$t/d"
        echo one > "$t/d/tool-linux-amd64"
        echo two > "$t/d/tool-1.0-rc.1-1.x86_64.rpm"
    }
    fresh
    : > "$t/output"
    shared release-hash "$t/d" > /dev/null
    sums=$(sed '1d;$d' "$t/output")
    is "sums" "$(wc -l <<< "$sums")" 2
    SUMS=$sums shared release-recheck "$t/d"
    echo x >> "$t/d/tool-linux-amd64"
    refuses "has changed" env SUMS="$sums" "${just[@]}" release-recheck "$t/d"
    fresh
    touch "$t/d/more"
    refuses "does not hold the files it should" env SUMS="$sums" "${just[@]}" release-recheck "$t/d"
    fresh
    rm "$t/d/tool-linux-amd64"
    refuses "does not hold the files it should" env SUMS="$sums" "${just[@]}" release-recheck "$t/d"
    refuses "SUMS is not set" env SUMS= "${just[@]}" release-recheck "$t/d"
    fresh
    ln -s /etc/passwd "$t/d/link"
    refuses "no plain file" shared release-hash "$t/d"
    fresh
    mkdir "$t/d/sub"
    refuses "no plain file" shared release-hash "$t/d"
    # shellcheck disable=SC2016 # it is a name
    for name in "a b" "-rf" $'a\nb' '$(id)' .hidden 'a~b' a..b a. a:b 'a#b'; do
        fresh
        touch -- "$t/d/$name"
        refuses "no plain file" shared release-hash "$t/d"
    done
    for name in SHA256SUMS SHA256SUMS.gpg x.sigstore.json x-provenance; do
        fresh
        touch "$t/d/$name"
        refuses "signing writes these" shared release-hash "$t/d"
    done
    rm -rf "$t/d"
    mkdir "$t/d"
    refuses "is empty" shared release-hash "$t/d"

    # sums of the build's own, which signing an RPM makes wrong, in any format
    sums() { (cd "$t/d" && SUMS=$(sha256sum -- *) && echo signed >> tool-1.0-rc.1-1.x86_64.rpm && export SUMS && RELEASE_SIGN_TEST=1 "${just[@]}" release-sums "$t/d"); }
    for format in 'sha256sum *' 'sha256sum --tag *' 'sha256sum * | tr a-f A-F' 'sha256sum *.rpm | cut -d" " -f1' 'sha256sum * | sed "s/$/\r/"'; do
        fresh
        (cd "$t/d" && eval "$format" > "$t/own")
        cp "$t/own" "$t/d/own.txt"
        refuses "holds the sum tool-1.0-rc.1-1.x86_64.rpm had before" sums
    done
    fresh
    (cd "$t/d" && sha256sum tool-linux-amd64 > own.txt)
    sums > /dev/null
    is "the sums of what is signed" "$(cd "$t/d" && sha256sum -c --quiet SHA256SUMS && wc -l < SHA256SUMS)" 3

    unsigned() { SUMS=$(cd "$t/d" && sha256sum -- *) RELEASE_UNSIGNED=1 "${just[@]}" release-sums "$t/d"; }

    # signed
    test=(env RELEASE_SIGN_TEST=1 "${just[@]}")
    fresh
    refuses "no SHA256SUMS" "${test[@]}" release-sign "$t/d"
    unsigned > /dev/null
    refuses "there already" unsigned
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
    fresh
    unsigned > /dev/null
    touch "$t/d/more"
    refuses "not exactly a release's files" "${test[@]}" release-sign "$t/d"
    is "signed" "$(find "$t/d" -name '*sigstore*' | wc -l)" 0

    # signed as in a release, by a stand-in for podman that keeps what cosign is asked
    mkdir "$t/cosign"
    cat > "$t/cosign/podman" << 'SH'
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
    # a name with .rpm in the middle is no RPM, whose signature would be looked for
    mkdir "$t/text" && echo changes > "$t/text/changelog.rpm.txt"
    SUMS=$(cd "$t/text" && sha256sum -- *) shared release-sums "$t/text" > /dev/null
    fresh
    unsigned > /dev/null
    : > "$t/output"
    "${keyless[@]}" release-sign "$t/d"
    # the last it gave: a job's output is the last of its name
    final=$(awk '/^sums<</ {s = ""; on = 1; next} /^END_OF_SUMS$/ {on = 0} on {s = s $0 "\n"} END {printf "%s", s}' "$t/output")
    # before any of it is public, the RPMs' own signatures
    cp -r "$t/d" "$t/rpms"
    rm "$t/rpms/SHA256SUMS" "$t/rpms/"*.sigstore.json
    SUMS=$(cd "$t/rpms" && sha256sum -- *) "${keyless[@]}" release-sums "$t/rpms" > /dev/null
    grep -qF "$t/rpms:/rpms:ro" "$t/rpm.log" || die "the RPMs' own signatures were not looked at"
    rm "$t/rpms/SHA256SUMS"
    touch "$t/unsigned"
    refuses "not signed by the published key" env SUMS="$(cd "$t/rpms" && sha256sum -- *)" "${keyless[@]}" release-sums "$t/rpms"
    [[ ! -e "$t/rpms/SHA256SUMS" ]] || die "sums of an RPM that is not signed"
    rm "$t/unsigned"
    grep -qx ACTIONS_ID_TOKEN_REQUEST_TOKEN "$t/podman" || die "cosign is not given the job's identity"
    pins='--certificate-oidc-issuer https://token.actions.githubusercontent.com --certificate-identity https://github.com/w/a/.github/workflows/release.yaml@refs/heads/main --certificate-github-workflow-repository o/r --certificate-github-workflow-ref refs/tags/v1.1.0'
    for f in SHA256SUMS tool-1.0-rc.1-1.x86_64.rpm tool-linux-amd64; do
        grep -qxF -- "sign-blob --yes --bundle $f.sigstore.json $f" "$t/cosign.log" || die "$f was not signed"
        grep -qxF -- "verify-blob $pins --bundle $f.sigstore.json $f" "$t/cosign.log" || die "$f was not verified: $(< "$t/cosign.log")"
        [[ "$f" == SHA256SUMS ]] || grep -qxF -- "verify-blob-attestation $pins --type slsaprovenance1 --bundle r-v1.1.0-provenance.sigstore.json $f" "$t/cosign.log" ||
            die "the provenance of $f was not verified"
    done
    # under act a tag's run is a dry run
    cp -r "$t/d" "$t/act"
    rm "$t/act/"*.sigstore.json
    ACT=true RELEASE_SIGN_TEST=1 GITHUB_OUTPUT='' "${keyless[@]}" release-sign "$t/act" > /dev/null || die "no test signing under act"
    cp -r "$t/d" "$t/two"
    echo garbage > "$t/two/zz-provenance.sigstore.json"
    refuses "not exactly a release's files" "${keyless[@]}" release-verify "$t/two"
    rm "$t/two/zz-provenance.sigstore.json"
    mv "$t/two/r-v1.1.0-provenance.sigstore.json" "$t/two/r-v1.0.0-provenance.sigstore.json"
    "${keyless[@]}" release-verify "$t/two" > /dev/null
    grep -q r-v1.0.0-provenance "$t/cosign.log" && die "another release's provenance was read"
    # a bundle named from the working directory
    cp "$t/bundle" "$t/repo/bundle"
    cp -r "$t/act" "$t/relative"
    rm "$t/relative/"*.sigstore.json
    GITHUB_OUTPUT='' "${keyless[@]::6}" PROVENANCE=bundle "${keyless[@]:6}" release-sign "$t/relative" > /dev/null
    rm "$t/repo/bundle"
    echo tool-linux-amd64 > "$t/bad"
    refuses "bad signature" "${keyless[@]}" release-verify "$t/d"
    rm "$t/bad"
    touch "$t/d/more"
    refuses "not exactly a release's files" shared release-files "$t/d"
    rm "$t/d/more"
    cp -r "$t/d" "$t/changed"
    echo x >> "$t/changed/tool-linux-amd64"
    refuses "FAILED" shared release-files "$t/changed"

    # the notes: titles only, since the last final release
    commit "feat: one"
    tag v1.0.0
    commit "feat: two"
    tag v1.1.0-rc.1
    commit $'fix: three\n\nbody'
    tag v1.1.0
    is "notes" "$(shared release-notes v1.1.0)" $'* fix: three\n* feat: two\n\n**Full changelog**: https://github.com/o/r/compare/v1.0.0...v1.1.0'
    is "the first release's notes" "$(shared release-notes v1.0.0)" "* feat: one"
    refuses "no tag v9.0.0 here" shared release-notes v9.0.0
    git clone -q --depth 1 --branch v1.1.0 "file://$t/repo" "$t/shallow" 2> /dev/null
    refuses "the history is cut off" {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/shallow" release-notes v1.1.0

    # drafted & published, against GitHub's releases as JSON in a file
    mkdir "$t/bin"
    cat > "$t/bin/gh" << 'SH'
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
    GITHUB_SHA=$(git -C "$t/repo" rev-parse HEAD)
    export GITHUB_SHA
    echo "$GITHUB_SHA" > "$t/commit"
    echo '[]' > "$t/releases"
    : > "$t/calls"
    SUMS=$(cd "$t/d" && sha256sum -- *)
    export SUMS
    is "the signing job's sums" "$final" "$SUMS"
    on() {
        local ref=$1; shift
        env GITHUB_REF="refs/$ref" "${just[@]}" "$@"
    }
    state() { jq -c '[.[] | [.id, .tag_name, .draft, .prerelease, (.assets | length)]]' "$t/releases"; }
    # before any of it
    ref=w/a/.github/workflows/release.yaml@refs/heads/main
    start() {
        : > "$t/output"
        JOB="{\"workflow_ref\": \"${2-$ref}\"}" WORKFLOW_REF=$ref on "tags/$1" release-start > /dev/null && cat "$t/output"
    }
    zeros=0000000000000000000000000000000000000000
    is "what follows the last release" "$(start v1.1.0)" "from=$(git -C "$t/repo" rev-parse 'v1.0.0^{commit}')"
    is "a prerelease" "$(start v1.1.0-rc.1)" "from=$(git -C "$t/repo" rev-parse 'v1.0.0^{commit}')"
    is "the first release" "$(start v1.0.0)" "from=$zeros"
    git -C "$t/repo" tag -a -m x v0.9.0 'v1.0.0^{commit}'
    commit "fix: four"
    tag v1.1.1
    is "the highest of several" "$(start v1.1.1)" "from=$(git -C "$t/repo" rev-parse 'v1.1.0^{commit}')"
    git -C "$t/repo" tag -d v1.1.1 v0.9.0 > /dev/null
    git -C "$t/repo" reset -q --hard HEAD~1
    for called in w/a/.github/workflows/release.yaml@refs/heads/x w/a/.github/workflows/release.yaml@refs/tags/v1 x/a/.github/workflows/release.yaml@refs/heads/main; do
        refuses "call it as $ref" start v1.1.0 "$called"
    done
    refuses "a workflow GitHub does not name" env JOB='{}' WORKFLOW_REF=$ref GITHUB_REF=refs/tags/v1.1.0 "${just[@]}" release-start
    refuses "not on a tag" env JOB='{}' WORKFLOW_REF=$ref GITHUB_REF=refs/heads/main "${just[@]}" release-start
    refuses "the history is cut off" env JOB="{\"workflow_ref\": \"$ref\"}" WORKFLOW_REF=$ref GITHUB_REF=refs/tags/v1.1.0 \
        {{ quote(just_executable()) }} --justfile just/shared.just --working-directory "$t/shallow" release-start
    echo '[{"id": 1, "tag_name": "v1.1.0", "draft": true}]' > "$t/releases"
    start v1.1.0 > /dev/null
    echo '[{"id": 1, "tag_name": "v1.1.0", "draft": false}]' > "$t/releases"
    refuses "is published already" start v1.1.0
    echo '[]' > "$t/releases"
    refuses "not on a tag" on heads/main release-draft "$t/d"
    refuses "is not vMAJOR.MINOR.PATCH" on tags/v1 release-draft "$t/d"
    refuses "SUMS is not set" env SUMS= GITHUB_REF=refs/tags/v1.1.0 "${just[@]}" release-draft "$t/d"
    # what was signed, put in place of again, with sums & signatures that agree with each other
    cp -r "$t/d" "$t/swapped"
    echo x > "$t/swapped/tool-linux-amd64"
    (cd "$t/swapped" && sha256sum tool-1.0-rc.1-1.x86_64.rpm tool-linux-amd64 > SHA256SUMS)
    shared release-files "$t/swapped" > /dev/null
    refuses "has changed" on tags/v1.1.0 release-draft "$t/swapped"
    mkdir "$t/unsigned"
    cp "$t/d/tool-linux-amd64" "$t/d/SHA256SUMS" "$t/unsigned"
    refuses "not exactly a release's files" env SUMS="$(cd "$t/unsigned" && sha256sum -- *)" GITHUB_REF=refs/tags/v1.1.0 "${just[@]}" release-draft "$t/unsigned"
    echo 0000 > "$t/commit"
    refuses "now names 0000" on tags/v1.1.0 release-draft "$t/d"
    refuses "now names 0000" on tags/v1.1.0 release-promote
    echo "$GITHUB_SHA" > "$t/commit"
    refuses "is not vMAJOR.MINOR.PATCH" on tags/v1 release-promote
    touch "$t/down"
    refuses "HTTP 502" on tags/v1.1.0 release-draft "$t/d"
    rm "$t/down"
    refuses "has no draft" on tags/v1.1.0 release-promote
    ACT=true on heads/main release-draft "$t/d" | grep -q "under act" || die "drafted under act"
    ACT=true on heads/main release-promote | grep -q "under act" || die "published under act"
    is "so far: calls" "$(< "$t/calls")" ""
    on tags/v1.1.0 release-draft "$t/d"
    is "a draft" "$(state)" '[[1,"v1.1.0",true,false,7]]'
    on tags/v1.1.0 release-draft "$t/d"
    is "a draft left is replaced" "$(grep -c DELETE "$t/calls") $(state)" '1 [[1,"v1.1.0",true,false,7]]'
    # an upload that failed, or a file changed since
    cp "$t/releases" "$t/whole"
    for broken in '.[0].assets[0].state = "starter"' 'del(.[0].assets[0])' '.[0].assets[0].digest = "sha256:0"' '.[0].assets += [{name: "x", digest: "sha256:0", state: "uploaded"}]'; do
        jq "$broken" "$t/whole" > "$t/releases"
        refuses "does not hold the files that were signed" on tags/v1.1.0 release-promote
    done
    jq '. + [.[0] | .id = 2]' "$t/whole" > "$t/releases"
    refuses "more than one release" on tags/v1.1.0 release-promote
    cp "$t/whole" "$t/releases"
    on tags/v1.1.0 release-promote
    is "published" "$(state)" '[[1,"v1.1.0",false,false,7]]'
    : > "$t/calls"
    on tags/v1.1.0 release-promote
    refuses "is published already" on tags/v1.1.0 release-draft "$t/d"
    is "published already: calls" "$(< "$t/calls")" ""
    on tags/v1.1.0-rc.1 release-draft "$t/d"
    is "a prerelease" "$(state)" '[[1,"v1.1.0",false,false,7],[2,"v1.1.0-rc.1",true,true,7]]'
    # with these published: is it the latest
    latest() {
        local tag=$1; shift
        : > "$t/calls"
        jq --arg tag "$tag" '[.[0] | .id = 1 | .tag_name = $tag | .draft = true] + [$ARGS.positional | to_entries[] | {id: (.key + 2), tag_name: .value, draft: false, prerelease: (.value | contains("-"))}]
            + [{id: 99, tag_name: "v99.0.0", draft: true, prerelease: false}]' "$t/whole" --args "$@" > "$t/releases"
        on "tags/$tag" release-promote > /dev/null
        sed 's/.*make_latest=//' "$t/calls"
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
    for f in SHA256SUMS $(awk '{print $2}' "$d/SHA256SUMS"); do
        [[ "$f" == SHA256SUMS ]] || get "$f"
        get "$f.sigstore.json"
    done
    get "spawnah-$tag-provenance.sigstore.json"
    verify() {
        env GITHUB_REPOSITORY=$repo GITHUB_REF=refs/tags/$tag WORKFLOW_REF=$repo/.github/workflows/release.yml@refs/tags/$tag GITHUB_OUTPUT= "$@" \
            {{ quote(just_executable()) }} --justfile just/shared.just release-verify "$d"
    }
    refuses() {
        local why=$1 out; shift
        if out=$(verify "$@" 2>&1); then
            echo "test-release-verify: accepted $*" >&2; exit 1
        fi
        grep -qF -- "$why" <<< "$out" || {
            echo "test-release-verify: refused, but not for '$why': $out" >&2; exit 1
        }
    }
    verify
    refuses "expected GithubWorkflowRepository" GITHUB_REPOSITORY=o/r
    refuses "expected GithubWorkflowRef" GITHUB_REF=refs/tags/v0.9.0
    refuses "no matching CertificateIdentity" WORKFLOW_REF=defrostediceman/actions/.github/workflows/release.yaml@refs/heads/main
    # the RPMs' own signatures, by the published key
    just --justfile just/shared.just rpm-verify "$d"
    mkdir "$d/none"
    just test-rpm-build "$d/none"
    if out=$(just --justfile just/shared.just rpm-verify "$d/none" 2>&1); then
        echo "test-release-verify: accepted an unsigned RPM" >&2; exit 1
    fi
    grep -qF "not signed by the published key" <<< "$out" || {
        echo "test-release-verify: $out" >&2; exit 1
    }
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
    out=$(dry) || {
        echo "$out" >&2; exit 1
    }
    for said in "2 files unchanged" "1 RPMs signed" "SHA256SUMS.gpg, by" "4 files signed" "release-dry-run: 8 files"; do
        grep -qF -- "$said" <<< "$out" || {
            echo "test-release-dry-run: not '$said': $out" >&2; exit 1
        }
    done
    [[ "$(sha256sum "$d/built/"*)" == "$before" ]] || {
        echo "test-release-dry-run: it changed the build" >&2; exit 1
    }
    (cd "$d/built" && sha256sum -- * > checksums.txt)
    if out=$(dry); then
        echo "test-release-dry-run: accepted sums of unsigned RPMs" >&2; exit 1
    fi
    grep -qF "had before it was signed" <<< "$out" || {
        echo "test-release-dry-run: $out" >&2; exit 1
    }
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
    die() {
        echo "test-release-sums-sign: $1" >&2; exit 1
    }
    refuses() {
        local why=$1 out; shift
        if out=$("$@" 2>&1); then die "accepted: $why"; fi
        grep -qF -- "$why" <<< "$out" || die "refused, but not for '$why': $out"
    }
    fresh() {
        rm -rf "$t/d"
        mkdir "$t/d"
        echo one > "$t/d/tool"
        (cd "$t/d" && sha256sum tool > SHA256SUMS)
    }
    fresh
    rm "$t/d/SHA256SUMS"
    refuses "no SHA256SUMS" sign
    fresh
    out=$(sign)
    grep -qF "no SUMS_SIGNING_KEY" <<< "$out" || die "$out"
    [[ ! -e "$t/d/SHA256SUMS.gpg" ]] || die "signed with no key"
    for image in tool_1.0_x86-64.raw{,.xz}; do
        fresh
        : > "$t/d/$image"
        refuses "which a release with a .raw image needs" sign
    done
    # another key than the published one's
    export GNUPGHOME=$t/gnupg
    mkdir -m 700 "$GNUPGHOME"
    gpg -q --batch --passphrase "" --quick-gen-key "not the published key" ed25519 sign 1d
    other=$(gpg -q --batch --armor --export-secret-keys)
    fresh
    refuses "is not the key of SUMS-GPG-KEY-defrostediceman" env SUMS_SIGNING_KEY="$other" just --justfile just/shared.just release-sums-sign "$t/d"
    [[ ! -e "$t/d/SHA256SUMS.gpg" ]] || die "signed with another key"
    fresh
    refuses "test signing refused" env GITHUB_REF=refs/tags/v1.0.0 RELEASE_SIGN_TEST=1 just --justfile just/shared.just release-sums-sign "$t/d"
    fresh
    RELEASE_SIGN_TEST=1 sign > /dev/null
    [[ -s "$t/d/SHA256SUMS.gpg" ]] || die "no SHA256SUMS.gpg"
    refuses "there already" env RELEASE_SIGN_TEST=1 just --justfile just/shared.just release-sums-sign "$t/d"
    # a release's files are exactly these, SHA256SUMS.gpg signed as the rest
    refuses "not exactly a release's files" env RELEASE_SIGN_TEST=1 GITHUB_OUTPUT= just --justfile just/shared.just release-files "$t/d"
    RELEASE_UNSIGNED=1 GITHUB_OUTPUT='' just --justfile just/shared.just release-files "$t/d" > /dev/null
    echo "test-release-sums-sign: ok"

# Run in CI: the release workflow keeps what makes it safe, which no run of it before a release would show
test-release-workflow:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016 # jq's variables, & GitHub's in what it looks for
    set -euo pipefail
    json() { podman run --rm -i --network=none {{ yq }} -o=json . < "$1"; }
    release=$(json .github/workflows/release.yaml) promote=$(json .github/workflows/promote.yaml) step=$(json release-step/action.yaml)
    holds() {
        local what=$1 doc=$2 want=$3
        [[ "$(jq "$want" <<< "$doc")" == true ]] || {
            echo "test-release-workflow: not so: $what" >&2; exit 1
        }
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
    for action in lint rpm-sign module-sign release-step; do
        holds "$action installs the podman it runs, with no key at hand" "$(json "$action/action.yaml")" '.runs.steps[1] | (.run | test("setup-podman install-podman")) and ((.env // {}) | tostring | test("key"; "i") | not)'
    done
    holds "a release is checked & built with the podman pull requests use" "$release" '[.jobs | to_entries[] | .key as $j | .value.steps[] | select((.uses // "") | test("setup-podman")) | [$j, .with]] == [["check", null], ["build", null]]'
    holds "no checkout keeps a token" "$release" '[.jobs[].steps[] | select((.uses // "") | test("checkout")) | .with] | length == 4 and all(. == {"fetch-depth": 0})'
    holds "no environment variables but the jobs' steps'" "$release" '.env == null and ([.jobs[].env // empty] == [])'
    holds "RPMs are signed with the real key" "$release" '[.jobs.sign.steps[2].with] == [{dir: "release", key: "${{{{ secrets.RPM_SIGNING_KEY }}"}]'
    holds "nothing after verify but by way of it" "$release" '(.jobs | map_values(.needs)) == {verify: null, check: "verify", build: ["verify", "check"], sign: "build", draft: "sign", promote: ["sign", "draft"]}'
    holds "no job runs whatever came before" "$release" '[.jobs[] | .if // empty] == ["inputs.promote"] and ([.. | .["continue-on-error"]? // empty] == [])'
    holds "no caller's code in verify, sign, draft or promote" "$release" "$steps"'[.jobs | .verify, .sign, .draft, .promote | .steps[] | select(.run or step("check") or step("build"))] == []'
    holds "sign checks nothing out" "$release" '[.jobs.sign.steps[].uses | select(test("checkout"))] == []'
    holds "verify reads the tag, then the workflow called" "$release" "$steps"'.jobs.verify.steps | (.[1].uses == "defrostediceman/actions/verify-tag@main") and (.[2] | step("start") and .with.job == "${{{{ toJSON(job) }}" and .with["workflow-ref"] == "defrostediceman/actions/.github/workflows/release.yaml@refs/heads/main")'
    holds "sign checks the build's sums first" "$release" "$steps"'.jobs.sign.steps | (.[0].uses | startswith("actions/download-artifact@")) and (.[1] | step("recheck") and .with.sums == "${{{{ needs.build.outputs.sums }}" and .if == null)'
    holds "sign signs as the workflow verify wants" "$release" "$steps"'[.jobs.verify.steps[], .jobs.sign.steps[] | .with["workflow-ref"] // empty] | length == 2 and .[0] == .[1]'
    holds "RPMs, sums, their OpenPGP signature, provenance, signatures, in that order" "$release" '[.jobs.sign.steps[] | .with.step // (.uses | sub("@.*"; "") | sub(".*/"; ""))] == ["download-artifact", "recheck", "rpm-sign", "sums", "sums-sign", "attest", "sign", "files", "upload-artifact"]'
    holds "draft & promote take what sign gave" "$release" "$steps"'[.jobs.draft.steps[], .jobs.promote.steps[] | select(step("draft") or step("promote")) | .with.sums] == ["${{{{ needs.sign.outputs.sums }}", "${{{{ needs.sign.outputs.sums }}"]'
    holds "the shared actions at main, & the others by their commit" "$release" '[.jobs[].steps[].uses // empty | select(test("^(defrostediceman/actions/[a-z-]+@main|actions/[a-z-]+@[0-9a-f]{40})$") | not)] == []'
    group=$(jq -c .jobs.draft.concurrency <<< "$release")
    [[ "$group" == *'github.ref '* && "$(jq -c .jobs.promote.concurrency <<< "$release")" == "$group" && "$(jq -c .jobs.promote.concurrency <<< "$promote")" == "$group" ]] || {
        echo "test-release-workflow: not so: drafts & promotions of a tag take turns" >&2; exit 1
    }
    holds "promote.yaml takes its sums & no more than it needs" "$promote" '.permissions == {} and .jobs.promote.permissions == {contents: "write"} and (.jobs.promote.steps | length) == 1 and .jobs.promote.steps[0].with == {step: "promote", sums: "${{{{ inputs.sums }}"}'
    holds "the step gives the token to those that need it" "$step" '.runs.steps[2].env.GH_TOKEN | contains("start") and contains("draft") and contains("promote") and (contains("sign") | not)'
    # the two recipes that run the caller's, which mustn't see the settings of release-step, such as STEP
    holds "check & build run the caller's recipes" "$release" "$steps"'(.jobs.check.steps[-1] | step("check") and .env == {CHECK: "${{{{ inputs.check }}"}) and (.jobs.build.steps[3] | step("build") and .env == {ASSETS: "${{{{ inputs.assets }}", TAG: "${{{{ needs.verify.outputs.tag }}"})'
    t=$(mktemp -d)
    trap 'rm -rf -- "$t"' EXIT
    printf 'ci:\n    @printf "ci "\ne2e:\n    @echo "e2e${STEP-}"\nassets tag dir:\n    @echo "{{{{ tag }}${STEP-}" > "{{{{ dir }}/version"\n' > "$t/justfile"
    shared() { env STEP=x RUNNER_TEMP="$t" just --justfile just/shared.just --working-directory "$t" "$1"; }
    ASSETS=assets TAG=v1.0.0 shared release-build
    [[ $(< "$t/release/version") == v1.0.0 ]] || {
        echo "test-release-workflow: build wrote $(< "$t/release/version")" >&2; exit 1
    }
    check() { CHECK=$1 shared release-check; }
    for names in "ci e2e" $'ci\ne2e\n' $'\n ci\te2e '; do [[ "$(check "$names")" == "ci e2e" ]] || {
        echo "test-release-workflow: check ran $(check "$names")" >&2; exit 1
    }; done
    for none in "" $' \n'; do if check "$none" > /dev/null 2>&1; then
        echo "test-release-workflow: no check passed" >&2; exit 1
    fi; done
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
    cat > "$t/repo/.github/workflows/ci.yaml" << 'YAML'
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
    run() {
        {{ quote(just_executable()) }} --justfile {{ quote(justfile_directory() / "just/shared.just") }} --working-directory "$PWD" act > "$t/log" 2>&1 || {
            cat "$t/log" >&2; exit 1
        }
    }
    gives() {
        grep -qF "a step has ACTIONS=<$1>" "$t/log" || {
            echo "test-act: a step was not given ACTIONS=<$1>:" >&2
            cat "$t/log" >&2; exit 1
        }
    }
    ACTIONS={{ quote(justfile_directory()) }} run
    gives {{ quote(justfile_directory()) }}
    ACTIONS='' run
    gives ""
    echo "test-act: ok"
