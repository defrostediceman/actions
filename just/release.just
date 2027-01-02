# finals: of the tags on stdin, the final releases', vMAJOR.MINOR.PATCH, lowest first
_finals := 'finals() { { grep -E "^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$" || true; } | sort -V; }'

# whole: fails if a shallow clone cuts off the history of the commit named
_whole := '''
whole() {
    local shallow history
    shallow=$(git rev-parse --git-path shallow)
    history=$(git rev-list "$1")
    if [[ -s "$shallow" ]] && grep -qxFf "$shallow" <<< "$history"; then
        echo "release: the history is cut off: check out with fetch-depth 0" >&2; return 1
    fi
}
'''

# just on the caller's own justfile, without the settings of release-step, which a recipe there could take for its own
_caller_just := "env -u STEP -u DIR -u SUMS -u PROVENANCE -u JOB -u WORKFLOW_REF -u RELEASE_UNSIGNED -u SUMS_SIGNING_KEY -u GH_TOKEN " + quote(just_executable())

# Fails unless TAG is vMAJOR.MINOR.PATCH, with an optional SemVer prerelease
[group('release')]
[positional-arguments]
release-check-tag tag:
    #!/usr/bin/env bash
    set -euo pipefail
    core='(0|[1-9][0-9]*)'
    pre='(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
    [[ "$1" =~ ^v$core\.$core\.$core(-$pre(\.$pre)*)?$ ]] || {
        echo "'$1' is not vMAJOR.MINOR.PATCH with an optional SemVer prerelease" >&2; exit 1
    }

# Prints the next release's tag, from the conventional commits since the last final release, or
# nothing. FLOOR, a vMAJOR.MINOR.PATCH, is counted from when there is no such release or it is older.
[group('release')]
release-next:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _finals }}
    {{ _whole }}
    final='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
    floor=${FLOOR:-}
    [[ -z "$floor" || "$floor" =~ $final ]] || {
        echo "release-next: the floor, $floor, is not vMAJOR.MINOR.PATCH" >&2; exit 1
    }
    # a release missing from a shallow clone would be counted from as if it were not there
    whole HEAD
    # the highest, which is not always the nearest
    last=$(git tag --merged HEAD | finals | tail -1)
    if [[ -n "$last" ]]; then
        range=refs/tags/$last..HEAD
        [[ -z "$floor" ]] || last=$(printf '%s\n' "$last" "$floor" | sort -V | tail -1)
    elif [[ -n "$floor" ]]; then
        last=$floor range=HEAD
    else
        echo "release-next: no release tag to count from: for a first release, give a floor, such as v0.0.0" >&2; exit 1
    fi
    [[ "$last" =~ $final ]]
    major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} patch=${BASH_REMATCH[3]}
    # a file, as the messages are parted by NULs & a failure in <(...) would go unseen
    messages=$(mktemp)
    trap 'rm -f -- "$messages"' EXIT
    git log -z --format=%B "$range" > "$messages"
    # 1 a patch, 2 a minor, 3 a major
    bump=0 re='^([a-z]+)(\([^)]*\))?(!)?: '
    while IFS= read -r -d '' message; do
        b=0
        if [[ "${message%%$'\n'*}" =~ $re ]]; then
            if [[ -n "${BASH_REMATCH[3]}" ]] || grep -qE '^BREAKING[ -]CHANGE: ' <<< "$message"; then
                b=3
            elif [[ "${BASH_REMATCH[1]}" == feat ]]; then
                b=2
            elif [[ "${BASH_REMATCH[1]}" =~ ^(fix|perf|revert)$ ]]; then
                b=1
            fi
        # GitHub's Revert button
        elif [[ "$message" == 'Revert "'* ]]; then
            b=1
        fi
        ((b <= bump)) || bump=$b
    done < "$messages"
    # before 1.0 a breaking change is a minor
    ((major > 0 || bump < 3)) || bump=2
    case $bump in
        3) echo "v$((major + 1)).0.0" ;;
        2) echo "v$major.$((minor + 1)).0" ;;
        1) echo "v$major.$minor.$((patch + 1))" ;;
    esac

# In CI, on a push to main: tags the commit with the next release's tag, if it calls for one, and
# starts WORKFLOW on that tag, since a tag the workflow's token makes starts none by itself. Run
# again, it starts WORKFLOW on a tag here that has no release & no run in progress. With no WORKFLOW it
# only tags. Under act it only says what it would do. The tag, if any, is the output `tag`.
[group('release')]
release-tag:
    #!/usr/bin/env bash
    set -euo pipefail
    {{ _finals }}
    just=({{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} --working-directory "$PWD")
    workflow=${WORKFLOW:-}
    [[ -z "$workflow" || "$workflow" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*\.ya?ml$ ]] || {
        echo "release-tag: $workflow is no workflow file's name" >&2; exit 1
    }
    # before a tag is made that nothing would release
    [[ -z "$workflow" ]] || git cat-file -e "HEAD:.github/workflows/$workflow" 2> /dev/null || {
        echo "release-tag: there is no .github/workflows/$workflow here" >&2; exit 1
    }
    if [[ "${ACT:-}" == true ]]; then
        tag=$("${just[@]}" release-next)
        echo "release-tag: under act: would release ${tag:-nothing}"
        exit 0
    fi
    [[ "${GITHUB_REF:-}" == refs/heads/main ]] || {
        echo "release-tag: only main is released, not ${GITHUB_REF:-}" >&2; exit 1
    }
    head=$(git rev-parse HEAD)
    [[ "$head" == "$GITHUB_SHA" ]] || {
        echo "release-tag: $head is checked out, not the $GITHUB_SHA that was pushed" >&2; exit 1
    }
    output() { echo "tag=$1" >> "${GITHUB_OUTPUT:-/dev/null}"; }
    start() { gh workflow run "$workflow" --repo "$GITHUB_REPOSITORY" --ref "$1"; }

    tag=$(git tag --points-at HEAD | finals | tail -1)
    if [[ -n "$tag" ]]; then
        output "$tag"
        [[ -n "$workflow" ]] || {
            echo "release-tag: this commit is $tag"; exit 0
        }
        found=$(gh release view "$tag" --repo "$GITHUB_REPOSITORY" --json isDraft --jq .isDraft 2>&1) || true
        [[ "$found" != false ]] || {
            echo "release-tag: $tag is released"; exit 0
        }
        # a draft is of a run that did not finish; any other failure says nothing of whether it is released
        [[ "$found" == true || "$found" == *"release not found"* ]] || {
            echo "release-tag: looking for the release of $tag: $found" >&2; exit 1
        }
        running=$(gh run list --repo "$GITHUB_REPOSITORY" --workflow "$workflow" --branch "$tag" --json status \
            --jq '[.[] | select(.status != "completed")] | length')
        if ((running > 0)); then
            echo "release-tag: $tag is being released"; exit 0
        fi
        start "$tag"
        echo "release-tag: started $workflow on $tag"
        exit 0
    fi
    # an older push run again: its commits are in a later release of main, which its version would
    # come after
    later=$(git tag --contains HEAD --merged refs/remotes/origin/main | finals | sed -n 1p)
    [[ -z "$later" ]] || {
        echo "release-tag: already in $later"; exit 0
    }
    tag=$("${just[@]}" release-next)
    [[ -n "$tag" ]] || {
        echo "release-tag: nothing to release"; exit 0
    }
    object=$(gh api "repos/$GITHUB_REPOSITORY/git/tags" -f tag="$tag" -f message="$tag" -f object="$head" -f type=commit --jq .sha)
    # fails if the tag is there already
    gh api "repos/$GITHUB_REPOSITORY/git/refs" -f ref="refs/tags/$tag" -f sha="$object" > /dev/null
    output "$tag"
    echo "release-tag: tagged $head $tag"
    [[ -z "$workflow" ]] || {
        start "$tag"
        echo "release-tag: started $workflow on it"
    }

# In CI, in a run started on a tag: fails unless the tag is a release's, annotated, on main and
# names the run's commit. The tag is the run's own, never an input: a signature names the run's ref.
[group('release')]
verify-tag:
    #!/usr/bin/env bash
    set -euo pipefail
    fail() {
        echo "::error::verify-tag: $1" >&2; exit 1
    }
    [[ "${GITHUB_REF:-}" == refs/tags/* ]] || fail "this run was started on ${GITHUB_REF:-nothing}, not on a tag"
    tag=${GITHUB_REF#refs/tags/}
    {{ quote(just_executable()) }} --justfile {{ quote(justfile()) }} release-check-tag "$tag"
    object=$(gh api "repos/$GITHUB_REPOSITORY/git/ref/tags/$tag" --jq 'select(.object.type == "tag") | .object.sha')
    [[ -n "$object" ]] || fail "$tag is not an annotated tag"
    info=$(gh api "repos/$GITHUB_REPOSITORY/git/tags/$object")
    jq -e --arg tag "$tag" --arg commit "$GITHUB_SHA" \
        '.tag == $tag and .object.type == "commit" and .object.sha == $commit' <<< "$info" > /dev/null ||
        fail "$tag does not name $GITHUB_SHA"
    # by its full name: a tag called origin/main would be found before the branch
    git rev-parse --verify -q refs/remotes/origin/main > /dev/null || fail "origin/main is not here: check out with fetch-depth 0"
    git merge-base --is-ancestor "$GITHUB_SHA" refs/remotes/origin/main || fail "$tag is not on main"
    printf 'tag=%s\ncommit=%s\n' "$tag" "$GITHUB_SHA" >> "${GITHUB_OUTPUT:-/dev/null}"
    echo "verify-tag: $tag is annotated, names $GITHUB_SHA & is on main"

# release.yaml's check job: runs the caller's recipes named in CHECK, on one line or several. With none, just would run the
# default one & pass
[group('release')]
release-check:
    #!/usr/bin/env bash
    set -euo pipefail
    read -rd '' -a recipes <<< "$CHECK" || true
    ((${#recipes[@]})) || {
        echo "release: check names no recipe" >&2; exit 1
    }
    {{ _caller_just }} "${recipes[@]}"

# release.yaml's build job: runs the caller's recipe ASSETS, given TAG & an empty directory
[group('release')]
release-build:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir "$RUNNER_TEMP/release"
    {{ _caller_just }} "$ASSETS" "$TAG" "$RUNNER_TEMP/release"
