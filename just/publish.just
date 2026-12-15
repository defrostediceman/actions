# A release's files: handed from the job that builds them to the one that signs, signed & published.
# The recipes here run none of the caller's code.

cosign_image := shell(_pin, source_directory() / "../Containerfile", "cosign")

# files: the names in the working directory, which must be plain files with plain names, & at least one
_files := '''
files() {
    local f found=false
    while IFS= read -r -d "" f; do
        f=${f#./} found=true
        [[ -f "$f" && ! -L "$f" && "$f" =~ ^[A-Za-z0-9_][A-Za-z0-9._~+-]*$ ]] || { echo "release: $f is no plain file with a plain name" >&2; return 1; }
        printf "%s\n" "$f"
    done < <(find . -mindepth 1 -maxdepth 1 -print0 | LC_ALL=C sort -z)
    [[ $found == true ]] || { echo "release: $PWD is empty" >&2; return 1; }
}
'''

# Prints the sums of the files in DIR, & gives them as the output `sums`
[group('release')]
[positional-arguments]
release-hash dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _files }}
    cd -- "$1"
    names=$(files)
    # names that signing adds would pass for its own
    if grep -E '^SHA256SUMS$|\.sigstore\.json$' <<<"$names" >&2; then echo "release-hash: signing writes these, not the build" >&2; exit 1; fi
    mapfile -t names <<<"$names"
    sums=$(sha256sum -- "${names[@]}")
    echo "$sums"
    printf 'sums<<END_OF_SUMS\n%s\nEND_OF_SUMS\n' "$sums" >> "${GITHUB_OUTPUT:-/dev/null}"

# Fails unless DIR holds exactly the files of SUMS, what release-hash gave, unchanged
[group('release')]
[positional-arguments]
release-recheck dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _files }}
    [[ -n "${SUMS:-}" ]] || { echo "release-recheck: SUMS is not set" >&2; exit 1; }
    cd -- "$1"
    names=$(files)
    diff <(sed 's/^[0-9a-f]* [ *]//' <<<"$SUMS" | LC_ALL=C sort) <(LC_ALL=C sort <<<"$names") >&2 \
        || { echo "release-recheck: $1 does not hold the files that were built" >&2; exit 1; }
    sha256sum --quiet --strict -c - <<<"$SUMS" || { echo "release-recheck: $1 changed since the build" >&2; exit 1; }
    echo "release-recheck: $(wc -l <<<"$names") files as built"

# Writes SHA256SUMS of every file in DIR, once the RPMs are signed: signing changes them
[group('release')]
[positional-arguments]
release-sums dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _files }}
    cd -- "$1"
    names=$(files)
    if grep -E '^SHA256SUMS$|\.sigstore\.json$' <<<"$names" >&2; then echo "release-sums: there already" >&2; exit 1; fi
    mapfile -t names <<<"$names"
    sha256sum -- "${names[@]}" > SHA256SUMS
    cat SHA256SUMS

# Signs each file in DIR, SHA256SUMS too, with the workflow's identity, & checks each signature as a
# user would: signed by WORKFLOW_REF, the reusable workflow, for this repository & the run's tag.
# PROVENANCE, the bundle of actions/attest, is put beside them. RELEASE_SIGN_TEST=1 signs with a key
# made for the run instead, logged nowhere, for dry runs & act.
[group('release')]
[positional-arguments]
release-sign dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _files }}
    dir=$(realpath -e -- "$1")
    cd -- "$dir"
    [[ "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || { echo "release-sign: GITHUB_REPOSITORY is not set" >&2; exit 1; }
    [[ -f SHA256SUMS ]] || { echo "release-sign: no SHA256SUMS in $1: release-sums writes it" >&2; exit 1; }
    names=$(files)
    if grep '\.sigstore\.json$' <<<"$names" >&2; then echo "release-sign: signed already" >&2; exit 1; fi
    sha256sum --quiet --strict -c SHA256SUMS
    mapfile -t names <<<"$names"
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    mkdir -m 0777 "$work/home"
    # a home of its own: cosign caches its trust root there
    run=(podman run --rm --security-opt label=disable --userns=keep-id --user "$(id -u):$(id -g)"
        -e HOME=/home -v "$work/home:/home" -v "$dir:/release" -w /release)
    if [[ "${RELEASE_SIGN_TEST:-}" == 1 ]]; then
        # a release signed with a key made for the run could be checked by no one
        if [[ "${GITHUB_REF:-}" == refs/tags/v* && "${ACT:-}" != true ]]; then
            echo "release-sign: test signing refused for the release of ${GITHUB_REF#refs/tags/}" >&2; exit 1
        fi
        echo "release-sign: signing with a key made for the run: these signatures verify with no identity" >&2
        tag=${GITHUB_REF_NAME:-test} tag=${tag//\//-}
        # what keyless signing fetches, which a key does not need
        "${run[@]}" {{ cosign_image }} initialize >/dev/null 2>&1
        run+=(--network=none -e COSIGN_PASSWORD=)
        "${run[@]}" {{ cosign_image }} generate-key-pair --output-key-prefix /home/key >/dev/null 2>&1
        sign=(--key /home/key.key --use-signing-config=false --tlog-upload=false)
        verify=(--key /home/key.pub --insecure-ignore-tlog=true)
    else
        [[ "${GITHUB_REF:-}" == refs/tags/* ]] || { echo "release-sign: this run was started on ${GITHUB_REF:-nothing}, not on a tag" >&2; exit 1; }
        tag=${GITHUB_REF#refs/tags/}
        {{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} release-check-tag "$tag"
        [[ -n "${WORKFLOW_REF:-}" ]] || { echo "release-sign: WORKFLOW_REF is not set" >&2; exit 1; }
        [[ -s "${PROVENANCE:-}" ]] || { echo "release-sign: PROVENANCE names no bundle" >&2; exit 1; }
        run+=(-e ACTIONS_ID_TOKEN_REQUEST_URL -e ACTIONS_ID_TOKEN_REQUEST_TOKEN)
        sign=()
        # the workflow signs for every repository that calls it, so its identity alone is not enough
        verify=(--certificate-oidc-issuer https://token.actions.githubusercontent.com
            --certificate-identity "https://github.com/$WORKFLOW_REF"
            --certificate-github-workflow-repository "$GITHUB_REPOSITORY"
            --certificate-github-workflow-ref "$GITHUB_REF")
    fi
    for f in "${names[@]}"; do
        "${run[@]}" {{ cosign_image }} sign-blob --yes "${sign[@]}" --bundle "$f.sigstore.json" "$f" >/dev/null
        "${run[@]}" {{ cosign_image }} verify-blob --bundle "$f.sigstore.json" "${verify[@]}" "$f"
    done
    [[ -z "${PROVENANCE:-}" ]] || cp -- "$PROVENANCE" "${GITHUB_REPOSITORY#*/}-$tag-provenance.sigstore.json"
    echo "release-sign: ${#names[@]} files signed"

# Fails unless DIR is a release: SHA256SUMS lists every file but the signatures, which are all there.
# RELEASE_UNSIGNED=1, for a private repository, wants no signature at all.
[group('release')]
[positional-arguments]
release-files dir:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _files }}
    cd -- "$1"
    names=$(files)
    [[ -f SHA256SUMS ]] || { echo "release-files: no SHA256SUMS" >&2; exit 1; }
    listed=$(sed 's/^[0-9a-f]* [ *]//' SHA256SUMS)
    want=$(printf '%s\n' "$listed" SHA256SUMS)
    if [[ "${RELEASE_UNSIGNED:-}" != 1 ]]; then
        want+=$'\n'$(sed 's/$/.sigstore.json/' <<<"$want")
        # the provenance, which a dry run has none of
        want+=$'\n'$(grep -E -- '-provenance\.sigstore\.json$' <<<"$names" || [[ "${RELEASE_SIGN_TEST:-}" == 1 ]] || echo "a -provenance.sigstore.json")
    fi
    diff <(sed '/^$/d' <<<"$want" | LC_ALL=C sort) <(LC_ALL=C sort <<<"$names") >&2 || { echo "release-files: not exactly a release's files" >&2; exit 1; }
    sha256sum --quiet --strict -c SHA256SUMS
    echo "release-files: $(wc -l <<<"$names") files"

# Prints the release notes of TAG: the titles of the commits since the last final release before it
[group('release')]
[positional-arguments]
release-notes tag:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _finals }}
    {{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} release-check-tag "$1"
    commit=$(git rev-parse --verify -q "refs/tags/$1^{commit}") || { echo "release-notes: no tag $1 here" >&2; exit 1; }
    last=$(git tag --merged "$commit" | finals | grep -vxF -- "$1" | tail -1 || true)
    git log --no-merges --format='* %s' ${last:+"refs/tags/$last.."}"$commit"
    [[ -z "$last" ]] || printf '\n**Full changelog**: https://github.com/%s/compare/%s...%s\n' "${GITHUB_REPOSITORY:-}" "$last" "$1"

# In CI, in a run started on a tag: makes the tag's draft release of the files in DIR. One left by a
# run that failed is replaced; one that is published is not touched.
[group('release')]
[positional-arguments]
release-draft dir:
    #!/usr/bin/env bash
    set -euo pipefail
    just=({{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} --working-directory "$PWD")
    fail() { echo "::error::release-draft: $1" >&2; exit 1; }
    [[ "${GITHUB_REF:-}" == refs/tags/* ]] || fail "this run was started on ${GITHUB_REF:-nothing}, not on a tag"
    tag=${GITHUB_REF#refs/tags/}
    "${just[@]}" release-check-tag "$tag"
    dir=$(realpath -e -- "$1")
    "${just[@]}" release-files "$dir"
    # the tag may have moved since the run began
    now=$(gh api "repos/$GITHUB_REPOSITORY/commits/$tag" --jq .sha)
    [[ "$now" == "$GITHUB_SHA" ]] || fail "$tag now names $now, not the $GITHUB_SHA that was built"
    notes=$(mktemp)
    trap 'rm -f -- "$notes"' EXIT
    "${just[@]}" release-notes "$tag" > "$notes"
    if draft=$(gh release view "$tag" --repo "$GITHUB_REPOSITORY" --json isDraft --jq .isDraft 2>&1); then
        [[ "$draft" == true ]] || fail "$tag is published already"
        gh release delete "$tag" --repo "$GITHUB_REPOSITORY" --yes
    else
        [[ "$draft" == *"release not found"* ]] || fail "looking for the release of $tag: $draft"
    fi
    pre=()
    [[ "$tag" != *-* ]] || pre=(--prerelease)
    gh release create "$tag" --repo "$GITHUB_REPOSITORY" --draft --verify-tag --title "$tag" --notes-file "$notes" "${pre[@]}" "$dir"/*
    echo "release-draft: $tag"

# In CI, in a run started on a tag: publishes the tag's draft. It is the latest only if no final
# release is higher, & never if it is a prerelease.
[group('release')]
release-promote:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _finals }}
    fail() { echo "::error::release-promote: $1" >&2; exit 1; }
    [[ "${GITHUB_REF:-}" == refs/tags/* ]] || fail "this run was started on ${GITHUB_REF:-nothing}, not on a tag"
    tag=${GITHUB_REF#refs/tags/}
    {{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} release-check-tag "$tag"
    now=$(gh api "repos/$GITHUB_REPOSITORY/commits/$tag" --jq .sha)
    [[ "$now" == "$GITHUB_SHA" ]] || fail "$tag now names $now, not the $GITHUB_SHA that was built"
    draft=$(gh release view "$tag" --repo "$GITHUB_REPOSITORY" --json isDraft --jq .isDraft)
    [[ "$draft" == true ]] || { echo "release-promote: $tag is published already"; exit 0; }
    latest=false
    if [[ "$tag" != *-* ]]; then
        published=$(gh release list --repo "$GITHUB_REPOSITORY" --exclude-pre-releases --exclude-drafts --limit 1000 --json tagName --jq '.[].tagName')
        [[ "$(printf '%s\n' "$published" "$tag" | finals | tail -1)" != "$tag" ]] || latest=true
    fi
    gh release edit "$tag" --repo "$GITHUB_REPOSITORY" --draft=false --latest="$latest"
    echo "release-promote: $tag is published (latest: $latest)"
