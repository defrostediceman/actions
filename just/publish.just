# A release's files: handed from the job that builds them to the one that signs, signed & published.
# The recipes here run none of the caller's code. What one job hands the next is checked against its
# sums, SUMS, which are a job's output: no other job can change those, as it might the files.

cosign_image := shell(_pin, source_directory() / "../Containerfile", "cosign")
sums_key := source_directory() / "../SUMS-GPG-KEY-defrostediceman"
# the check systemd-pull runs for systemd-sysupdate & importctl, with KEYRING the public key
_sums_gpg_verify := 'gpg --no-options --no-default-keyring --no-auto-key-locate --no-auto-check-trustdb --batch --trust-model=always --homedir "$(mktemp -d)" --keyring="$KEYRING" --verify SHA256SUMS.gpg SHA256SUMS'

# files: the names in the working directory, which must be plain files with plain names, & at least
#   one. GitHub renames an asset with any other character, or two dots together or a dot at an end.
# names: of the sums on stdin, the files'
# give: the sums of the files named, also as the output `sums`
# on_tag: sets tag, the run's, which must be a release's
_publish := '''
files() {
    local f found=false
    while IFS= read -r -d "" f; do
        f=${f#./} found=true
        [[ -f "$f" && ! -L "$f" && "$f" =~ ^[A-Za-z0-9_][A-Za-z0-9_+-]*(\.[A-Za-z0-9_+-]+)*$ ]] || {
            printf "release: %q is no plain file with a name GitHub keeps: letters, digits, _ + - & single dots\n" "$f" >&2; return 1
        }
        printf "%s\n" "$f"
    done < <(find . -mindepth 1 -maxdepth 1 -print0 | LC_ALL=C sort -z)
    [[ $found == true ]] || {
        echo "release: $PWD is empty" >&2; return 1
    }
}
names() { sed "s/^[0-9a-f]* [ *]//" | LC_ALL=C sort; }
give() {
    local sums
    sums=$(sha256sum -- "$@")
    echo "$sums"
    printf "sums<<END_OF_SUMS\n%s\nEND_OF_SUMS\n" "$sums" >> "${GITHUB_OUTPUT:-/dev/null}"
}
on_tag() {
    [[ "${GITHUB_REF:-}" == refs/tags/* ]] || {
        echo "release: this run was started on ${GITHUB_REF:-nothing}, not on a tag" >&2; return 1
    }
    tag=${GITHUB_REF#refs/tags/}
    "${just[@]}" release-check-tag "$tag"
}
''' + "just=(" + quote(just_executable()) + " --justfile " + quote(justfile()) + " --working-directory \"$PWD\")\n"

# unmoved: fails if the run's tag has moved since it began. By its full name: a branch named as the
#   tag would be found before it.
# releases: the ids of the tag's releases, with true for a draft
_github := '''
unmoved() {
    local now
    now=$(gh api "repos/$GITHUB_REPOSITORY/commits/refs/tags/$tag" --jq .sha)
    [[ "$now" == "$GITHUB_SHA" ]] || {
        echo "::error::release: $tag now names $now, not the $GITHUB_SHA that was built" >&2; return 1
    }
}
releases() {
    gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" |
        jq -r --arg tag "$tag" ".[] | select(.tag_name == \$tag) | \"\(.id) \(.draft)\""
}
'''

# Prints the sums of the files the build made in DIR, & gives them as the output `sums`
[group('release')]
[positional-arguments]
release-hash dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _publish }}
    cd -- "$1"
    names=$(files)
    # names that signing adds would pass for its own
    if grep -E '^SHA256SUMS(\.gpg)?$|\.sigstore\.json$|-provenance$' <<< "$names" >&2; then
        echo "release-hash: signing writes these, not the build" >&2; exit 1
    fi
    # systemd-pull reads a file's own sums before SHA256SUMS, & fails on one SHA256SUMS.gpg does not cover
    if grep -E '\.sha256(\.asc|\.gpg)?$' <<< "$names" >&2; then
        echo "release-hash: systemd-pull would take these for the sums of their files: SHA256SUMS has them" >&2; exit 1
    fi
    mapfile -t names <<< "$names"
    give "${names[@]}"

# Fails unless DIR holds exactly the files of SUMS, an earlier job's output, unchanged
[group('release')]
[positional-arguments]
release-recheck dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _publish }}
    [[ -n "${SUMS:-}" ]] || {
        echo "release-recheck: SUMS is not set" >&2; exit 1
    }
    cd -- "$1"
    names=$(files)
    diff <(names <<< "$SUMS") <(LC_ALL=C sort <<< "$names") >&2 || {
        echo "release-recheck: $1 does not hold the files it should" >&2; exit 1
    }
    sha256sum --quiet --strict -c - <<< "$SUMS" || {
        echo "release-recheck: $1 has changed" >&2; exit 1
    }
    echo "release-recheck: $(wc -l <<< "$names") files unchanged"

# Writes SHA256SUMS of every file in DIR, once the RPMs are signed: signing changes them. SUMS is what
# release-hash gave, from before. This comes before anything of the release is made public, so an RPM
# the published key did not sign is refused here, but with RELEASE_UNSIGNED=1 or RELEASE_SIGN_TEST=1.
[group('release')]
[positional-arguments]
release-sums dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _publish }}
    cd -- "$1"
    names=$(files)
    if grep -E '^SHA256SUMS(\.gpg)?$|\.sigstore\.json$|-provenance$' <<< "$names" >&2; then
        echo "release-sums: there already" >&2; exit 1
    fi
    mapfile -t names <<< "$names"
    # a file of the build's that holds the SHA-256 sum a file had before it was signed, however it is
    # laid out, would be published wrong
    while read -r sum name; do
        [[ -f "$name" && "$(sha256sum < "$name")" != "$sum "* ]] || continue
        if grep -laiF -- "$sum" "${names[@]}" >&2; then
            echo "release-sums: that holds the sum $name had before it was signed: leave the RPMs out of it" >&2; exit 1
        fi
    done <<< "${SUMS:?}"
    if [[ "${RELEASE_UNSIGNED:-}" != 1 && "${RELEASE_SIGN_TEST:-}" != 1 && "${names[*]} " == *".rpm "* ]]; then "${just[@]}" rpm-verify "$PWD"; fi
    sha256sum -- "${names[@]}" > SHA256SUMS
    cat SHA256SUMS

# Writes SHA256SUMS.gpg, a detached OpenPGP signature of DIR's SHA256SUMS by SUMS_SIGNING_KEY, the
# Ed25519 key of the published SUMS-GPG-KEY-defrostediceman, for systemd-sysupdate & importctl, whose
# GnuPG checks no post-quantum key. A key that is not its private half fails, and the signature is
# checked as systemd-pull checks it. With no SUMS_SIGNING_KEY there is none, which fails if there
# is a .raw image, as systemd-sysupdate updates those. RELEASE_SIGN_TEST=1 signs with a key made for the run instead, for dry runs &
# act. After release-sums & before release-sign, which signs it with the rest.
[group('release')]
[positional-arguments]
release-sums-sign dir:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(realpath -e -- "$1")
    [[ "$dir" != *:* ]] || {
        echo "release-sums-sign: podman mounts no directory with a : in its name" >&2; exit 1
    }
    [[ -f "$dir/SHA256SUMS" ]] || {
        echo "release-sums-sign: no SHA256SUMS in $1: release-sums writes it" >&2; exit 1
    }
    [[ ! -e "$dir/SHA256SUMS.gpg" ]] || {
        echo "release-sums-sign: SHA256SUMS.gpg is there already" >&2; exit 1
    }
    test=false
    if [[ "${RELEASE_SIGN_TEST:-}" == 1 ]]; then
        # a release signed with a key made for the run could be checked by no one
        if [[ "${GITHUB_REF:-}" == refs/tags/v* && "${ACT:-}" != true ]]; then
            echo "release-sums-sign: test signing refused for the release of ${GITHUB_REF#refs/tags/}" >&2; exit 1
        fi
        echo "release-sums-sign: signing with a key made for the run: SHA256SUMS.gpg verifies with no published key" >&2
        test=true
    elif [[ -z "${SUMS_SIGNING_KEY:-}" ]]; then
        # hosts that update an image with systemd-sysupdate & Verify=yes would refuse the release
        if [[ -n $(find "$dir" -maxdepth 1 -name '*.raw*' -print -quit) ]]; then
            echo "::error::release-sums-sign: no SUMS_SIGNING_KEY, which a release with a .raw image needs: is it in the release environment, & does the caller pass it?"
            exit 1
        fi
        echo "release-sums-sign: no SUMS_SIGNING_KEY, so no SHA256SUMS.gpg"
        exit 0
    fi
    keys=$(mktemp -d)
    trap 'rm -rf -- "$keys"' EXIT
    if [[ $test == false ]]; then
        (umask 077 && printf '%s\n' "$SUMS_SIGNING_KEY" > "$keys/private")
        cp -- "{{ sums_key }}" "$keys/public"
    fi
    # label=disable, not :z, which would relabel the caller's files
    podman run --rm --network=none --security-opt label=disable -e TEST="$test" -v "$dir:/release" -v "$keys:/keys" -w /release \
        {{ fedora_image }} bash -euo pipefail -c '
        command -v gpg >/dev/null || { echo "release-sums-sign: the image has no gpg" >&2; exit 1; }
        export GNUPGHOME=$(mktemp -d)
        if [[ $TEST == true ]]; then
            gpg -q --batch --passphrase "" --quick-gen-key "release-sums-sign test" ed25519 sign 1d
            gpg -q --batch --armor --export-secret-keys > /keys/private
            gpg -q --batch --armor --export > /keys/public
            rm -rf "$GNUPGHOME"; GNUPGHOME=$(mktemp -d)
        fi
        fingerprints() { gpg --batch --with-colons --show-keys "$1" 2>/dev/null | awk -F: "/^fpr:/ {print \$10; exit}"; }
        want=$(fingerprints /keys/public)
        [[ -n $want ]] || { echo "release-sums-sign: the public key is no OpenPGP key" >&2; exit 1; }
        [[ $(fingerprints /keys/private) == "$want" ]] \
            || { echo "release-sums-sign: SUMS_SIGNING_KEY is not the key of SUMS-GPG-KEY-defrostediceman" >&2; exit 1; }
        gpg -q --batch --import /keys/private
        gpg -q --batch --local-user "$want!" --detach-sign --output SHA256SUMS.gpg SHA256SUMS
        gpg -q --batch --dearmor < /keys/public > /keys/pubring.gpg
        KEYRING=/keys/pubring.gpg
        {{ _sums_gpg_verify }} 2>/dev/null || { echo "release-sums-sign: SHA256SUMS.gpg does not verify as systemd-pull checks it" >&2; exit 1; }
        echo "release-sums-sign: SHA256SUMS.gpg, by $want"'

# Signs each file in DIR, SHA256SUMS too, with the identity of WORKFLOW_REF, the reusable workflow
# this runs in, puts PROVENANCE, the bundle of actions/attest, beside them, & checks it all with
# release-verify. RELEASE_SIGN_TEST=1 signs with a key made for the run instead, logged nowhere, for
# dry runs & act. The sums of what DIR then holds are the output `sums`.
[group('release')]
[positional-arguments]
release-sign dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _publish }}
    dir=$(realpath -e -- "$1")
    [[ "$dir" != *:* ]] || {
        echo "release-sign: podman mounts no directory with a : in its name" >&2; exit 1
    }
    test=${RELEASE_SIGN_TEST:-}
    if [[ "$test" == 1 ]]; then
        # a release signed with a key made for the run could be checked by no one
        if [[ "${GITHUB_REF:-}" == refs/tags/v* && "${ACT:-}" != true ]]; then
            echo "release-sign: test signing refused for the release of ${GITHUB_REF#refs/tags/}" >&2; exit 1
        fi
        echo "release-sign: signing with a key made for the run: these signatures verify with no identity" >&2
    else
        on_tag
        [[ "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || {
            echo "release-sign: GITHUB_REPOSITORY is not set" >&2; exit 1
        }
        [[ -n "${WORKFLOW_REF:-}" ]] || {
            echo "release-sign: WORKFLOW_REF is not set" >&2; exit 1
        }
        [[ -s "${PROVENANCE:-}" ]] || {
            echo "release-sign: PROVENANCE names no bundle" >&2; exit 1
        }
        # it is read from another directory, after signing
        PROVENANCE=$(realpath -e -- "$PROVENANCE")
    fi
    # exactly what SHA256SUMS lists: a signature in the public log cannot be taken back
    GITHUB_OUTPUT='' RELEASE_UNSIGNED=1 "${just[@]}" release-files "$dir"
    cd -- "$dir"
    names=$(files)
    mapfile -t names <<< "$names"
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    mkdir -m 0777 "$work/home"
    # a home of its own: cosign caches its trust root there
    run=(podman run --rm --security-opt label=disable --userns=keep-id --user "$(id -u):$(id -g)"
        -e HOME=/home -v "$work/home:/home" -v "$dir:/release" -w /release)
    # cosign says much when all is well
    quietly() {
        "$@" > "$work/log" 2>&1 || {
            cat "$work/log" >&2; return 1
        }
    }
    if [[ "$test" == 1 ]]; then
        # what keyless signing fetches, which a key does not need
        quietly "${run[@]}" {{ cosign_image }} initialize
        run+=(--network=none -e COSIGN_PASSWORD=)
        quietly "${run[@]}" {{ cosign_image }} generate-key-pair --output-key-prefix /home/key
        for f in "${names[@]}"; do
            quietly "${run[@]}" {{ cosign_image }} sign-blob --yes --key /home/key.key --use-signing-config=false --tlog-upload=false \
                --bundle "$f.sigstore.json" "$f"
            quietly "${run[@]}" {{ cosign_image }} verify-blob --key /home/key.pub --insecure-ignore-tlog=true --bundle "$f.sigstore.json" "$f"
        done
    else
        run+=(-e ACTIONS_ID_TOKEN_REQUEST_URL -e ACTIONS_ID_TOKEN_REQUEST_TOKEN)
        for f in "${names[@]}"; do quietly "${run[@]}" {{ cosign_image }} sign-blob --yes --bundle "$f.sigstore.json" "$f"; done
        cp -- "$PROVENANCE" "${GITHUB_REPOSITORY#*/}-$tag-provenance.sigstore.json"
        "${just[@]}" release-verify "$dir"
    fi
    "${just[@]}" release-files "$dir"
    echo "release-sign: ${#names[@]} files signed"

# Checks the signatures & provenance of the release in DIR as a user would: made by WORKFLOW_REF for
# GITHUB_REPOSITORY & its tag GITHUB_REF. The workflow signs for every repository that calls it, so
# its identity alone is not enough.
[group('release')]
[positional-arguments]
release-verify dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _publish }}
    dir=$(realpath -e -- "$1")
    on_tag
    GITHUB_OUTPUT='' RELEASE_SIGN_TEST='' RELEASE_UNSIGNED='' "${just[@]}" release-files "$dir"
    cd -- "$dir"
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    mkdir -m 0777 "$work/home"
    cosign() {
        local how=$1; shift
        podman run --rm --security-opt label=disable --userns=keep-id --user "$(id -u):$(id -g)" \
            -e HOME=/home -v "$work/home:/home" -v "$dir:/release:ro" -w /release {{ cosign_image }} "$how" \
            --certificate-oidc-issuer https://token.actions.githubusercontent.com \
            --certificate-identity "https://github.com/${WORKFLOW_REF:?}" \
            --certificate-github-workflow-repository "${GITHUB_REPOSITORY:?}" \
            --certificate-github-workflow-ref "$GITHUB_REF" "$@" > "$work/log" 2>&1 || {
                echo "release-verify: ${*: -1}: $(cat "$work/log")" >&2; return 1
            }
    }
    provenance=${GITHUB_REPOSITORY#*/}-$tag-provenance.sigstore.json
    listed=$(names < SHA256SUMS)
    cosign verify-blob --bundle SHA256SUMS.sigstore.json SHA256SUMS
    gpg=""
    if [[ -f SHA256SUMS.gpg ]]; then
        cosign verify-blob --bundle SHA256SUMS.gpg.sigstore.json SHA256SUMS.gpg
        # with the GnuPG of the pinned Fedora, as sums-sign checked it, not the runner's
        podman run --rm --network=none --security-opt label=disable -v "$dir:/release:ro" -v "{{ sums_key }}:/key:ro" -w /release \
            {{ fedora_image }} bash -euo pipefail -c '
            gpg -q --batch --homedir "$(mktemp -d)" --dearmor < /key > /tmp/pubring.gpg
            KEYRING=/tmp/pubring.gpg
            {{ _sums_gpg_verify }}' > "$work/log" 2>&1 || {
                echo "release-verify: SHA256SUMS.gpg: $(cat "$work/log")" >&2; exit 1
            }
        gpg=", & SHA256SUMS by SUMS-GPG-KEY-defrostediceman"
    fi
    while IFS= read -r f; do
        cosign verify-blob --bundle "$f.sigstore.json" "$f"
        cosign verify-blob-attestation --type slsaprovenance1 --bundle "$provenance" "$f"
    done <<< "$listed"
    echo "release-verify: $tag: $(wc -l <<< "$listed") files, their sums & provenance are signed for $GITHUB_REPOSITORY by $WORKFLOW_REF$gpg"

# Fails unless DIR is a release: SHA256SUMS lists every file but the signatures, which are all there.
# RELEASE_UNSIGNED=1, for a private repository, wants no signature at all. The sums of all it holds,
# for the job that publishes them, are the output `sums`.
[group('release')]
[positional-arguments]
release-files dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _publish }}
    cd -- "$1"
    names=$(files)
    [[ -f SHA256SUMS ]] || {
        echo "release-files: no SHA256SUMS in $1: release-sums writes it" >&2; exit 1
    }
    want=$(
        names < SHA256SUMS
        echo SHA256SUMS
    )
    # for sysupdate, when the caller has a key: signed by Sigstore as the rest
    if [[ -f SHA256SUMS.gpg ]]; then want+=$'\n'SHA256SUMS.gpg; fi
    if [[ "${RELEASE_UNSIGNED:-}" != 1 ]]; then
        # shellcheck disable=SC2001 # at the end of each line
        want+=$'\n'$(sed 's/$/.sigstore.json/' <<< "$want")
        # one & no more, which a test has none of
        if [[ "${RELEASE_SIGN_TEST:-}" != 1 ]]; then
            want+=$'\n'$(grep -E -- '-provenance\.sigstore\.json$' <<< "$names" | sed -n 1p | grep . || echo "a -provenance.sigstore.json")
        fi
    fi
    diff <(LC_ALL=C sort <<< "$want") <(LC_ALL=C sort <<< "$names") >&2 || {
        echo "release-files: not exactly a release's files" >&2; exit 1
    }
    sha256sum --quiet --strict -c SHA256SUMS
    mapfile -t names <<< "$names"
    give "${names[@]}" > /dev/null
    echo "release-files: ${#names[@]} files"

# Prints the release notes of TAG: the titles of the commits since the last final release before it
[group('release')]
[positional-arguments]
release-notes tag:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _finals }}
    {{ _whole }}
    {{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} release-check-tag "$1"
    commit=$(git rev-parse --verify -q "refs/tags/$1^{commit}") || {
        echo "release-notes: no tag $1 here" >&2; exit 1
    }
    whole "$commit"
    tags=$(git tag --merged "$commit")
    last=$(finals <<< "$tags" | { grep -vxF -- "$1" || true; } | tail -1)
    # no more than GitHub's 125000 characters hold
    git log --no-merges -n 500 --format='* %<(200,trunc)%s' ${last:+"refs/tags/$last.."}"$commit" | sed 's/ *$//'
    [[ -z "$last" ]] || printf '\n**Full changelog**: https://github.com/%s/compare/%s...%s\n' "${GITHUB_REPOSITORY:-}" "$last" "$1"

# In CI, in a run started on a tag: makes the tag's draft release of the files in DIR, which must be
# those of SUMS, what the signing job gave. A draft left by a run that failed is replaced; a release
# that is published is not touched. Under act it only says what it would do.
[group('release')]
[positional-arguments]
release-draft dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _publish }}
    {{ _github }}
    dir=$(realpath -e -- "$1")
    "${just[@]}" release-recheck "$dir"
    GITHUB_OUTPUT='' "${just[@]}" release-files "$dir"
    if [[ "${ACT:-}" == true ]]; then
        echo "release-draft: under act: would draft these"; exit 0
    fi
    on_tag
    unmoved
    notes=$(mktemp)
    trap 'rm -f -- "$notes"' EXIT
    "${just[@]}" release-notes "$tag" > "$notes"
    there=$(releases)
    if grep -q ' false$' <<< "$there"; then
        echo "::error::release-draft: $tag is published already" >&2; exit 1
    fi
    # by its id: its tag could be another release's by now. The workflow runs once at a time for a tag,
    # so no other run publishes this one meanwhile.
    while read -r id _; do
        [[ -z "$id" ]] || gh api -X DELETE "repos/$GITHUB_REPOSITORY/releases/$id"
    done <<< "$there"
    pre=()
    [[ "$tag" != *-* ]] || pre=(--prerelease)
    cd -- "$dir"
    gh release create "$tag" --repo "$GITHUB_REPOSITORY" --draft --verify-tag --title "$tag" --notes-file "$notes" "${pre[@]}" ./*
    echo "release-draft: $tag"

# In CI, in a run started on a tag: publishes the tag's draft, if it holds exactly the files of SUMS,
# what the signing job gave. It is the latest only if no final release is higher, & never if it is a
# prerelease. Under act it only says what it would do.
[group('release')]
release-promote:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _finals }}
    {{ _publish }}
    {{ _github }}
    if [[ "${ACT:-}" == true ]]; then
        echo "release-promote: under act: would publish the draft"; exit 0
    fi
    on_tag
    [[ -n "${SUMS:-}" ]] || {
        echo "release-promote: SUMS is not set" >&2; exit 1
    }
    unmoved
    # GitHub may not list a draft made a moment ago
    for wait in 5 5 0; do
        there=$(releases)
        [[ -z "$there" ]] || break
        sleep "$wait"
    done
    [[ -n "$there" ]] || {
        echo "::error::release-promote: $tag has no draft" >&2; exit 1
    }
    [[ $(wc -l <<< "$there") == 1 ]] || {
        echo "::error::release-promote: $tag has more than one release" >&2; exit 1
    }
    read -r id draft <<< "$there"
    # an upload that failed leaves a draft with files missing
    assets=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases/$id/assets?per_page=100" |
        jq -r '.[] | select(.state == "uploaded") | "\(.digest | ltrimstr("sha256:"))  \(.name)"')
    diff <(LC_ALL=C sort <<< "$SUMS") <(LC_ALL=C sort <<< "$assets") >&2 || {
        echo "::error::release-promote: $tag does not hold the files that were signed" >&2; exit 1
    }
    if [[ "$draft" == false ]]; then
        echo "release-promote: $tag is published already"; exit 0
    fi
    latest=false
    published=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" | jq -r '.[] | select(.draft or .prerelease | not) | .tag_name')
    [[ "$(printf '%s\n' "$published" "$tag" | finals | tail -1)" != "$tag" ]] || latest=true
    gh api -X PATCH "repos/$GITHUB_REPOSITORY/releases/$id" -f tag_name="$tag" -F draft=false -f make_latest="$latest" > /dev/null
    echo "release-promote: $tag is published (latest: $latest)"

# In CI, in a run started on a tag, before anything is built: fails unless JOB, the job context, is of
# WORKFLOW_REF, which the signatures will name, & the tag is not published. Gives the output `from`,
# the commit of the last final release before the tag, or zeros: what is linted is what comes after.
[group('release')]
release-start:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _finals }}
    {{ _whole }}
    {{ _publish }}
    {{ _github }}
    on_tag
    called=$(jq -r '.workflow_ref // "a workflow GitHub does not name"' <<< "${JOB:?}")
    [[ "$called" == "${WORKFLOW_REF:?}" ]] || {
        echo "::error::release: called as $called: call it as $WORKFLOW_REF" >&2; exit 1
    }
    there=$(releases)
    # a second signing would put other files' signatures for the tag in the public log
    if grep -q ' false$' <<< "$there"; then
        echo "::error::release: $tag is published already" >&2; exit 1
    fi
    commit=$(git rev-parse --verify -q "refs/tags/$tag^{commit}") || {
        echo "release-start: no tag $tag here" >&2; exit 1
    }
    whole "$commit"
    tags=$(git tag --merged "$commit")
    last=$(finals <<< "$tags" | { grep -vxF -- "$tag" || true; } | tail -1)
    from=0000000000000000000000000000000000000000
    [[ -z "$last" ]] || from=$(git rev-parse "refs/tags/$last^{commit}")
    echo "from=$from" >> "${GITHUB_OUTPUT:-/dev/null}"
    echo "release-start: $tag, after ${last:-nothing}"

# Takes the files the caller's build wrote in DIR as far as a release would go without publishing it:
# handed on, signed with keys made for the run & checked. For pull requests & act. DIR is not changed.
[group('release')]
[positional-arguments]
release-dry-run dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _publish }}
    unset GITHUB_OUTPUT GITHUB_REF
    "${just[@]}" release-hash "$1" > /dev/null
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    cp -r -- "$1" "$work/release"
    SUMS=$(cd "$1" && sha256sum -- *)
    export SUMS
    "${just[@]}" release-recheck "$work/release"
    if compgen -G "$work/release/*.rpm" > /dev/null; then RPM_SIGN_TEST=1 "${just[@]}" rpm-sign "$work/release"; fi
    RELEASE_SIGN_TEST=1 "${just[@]}" release-sums "$work/release"
    RELEASE_SIGN_TEST=1 "${just[@]}" release-sums-sign "$work/release"
    RELEASE_SIGN_TEST=1 "${just[@]}" release-sign "$work/release"
    echo "release-dry-run: $(find "$work/release" -type f | wc -l) files, signed as a release's would be but its provenance"
