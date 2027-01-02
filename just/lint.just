_pin := 'v=$(sed -nE "s/^FROM[[:space:]]+([^[:space:]]+)[[:space:]]+AS[[:space:]]+$2[[:space:]]*\r?$/\1/Ip" "$1"); [ -n "$v" ] && [ "$(printf "%s\n" "$v" | wc -l)" -eq 1 ] || { echo "$1: need exactly one FROM ... AS $2" >&2; exit 1; }; printf %s "$v"'
commitlint_image := shell(_pin, source_directory() / "../Containerfile", "commitlint")
commitlint_config := source_directory() / "../commitlint.config.mjs"

# Lints TITLE as conventional, or else every commit of FROM..TO but merges, each message as one
[group('lint')]
lint:
    #!/usr/bin/env bash
    set -euo pipefail
    # label=disable, not :z, which would relabel the file on the host
    commitlint=(podman run --rm -i --security-opt label=disable
        -v "{{ commitlint_config }}:/etc/commitlint/commitlint.config.mjs:ro"
        {{ commitlint_image }} --config /etc/commitlint/commitlint.config.mjs)
    if [[ -n "${TITLE:-}" ]]; then
        printf '%s\n' "$TITLE" | "${commitlint[@]}"
        echo "lint: title ok"
        exit 0
    fi
    [[ -n "${FROM:-}" ]] || {
        echo "lint: give TITLE, or FROM (and TO) for a range" >&2; exit 1
    }
    to=$(git rev-parse --verify -q "${TO:-HEAD}^{commit}") || {
        echo "lint: no commit ${TO:-HEAD}" >&2; exit 1
    }
    # all zeros, as a branch's first push has: everything up to TO
    from=
    if [[ "$FROM" =~ ^0+$ ]]; then
        range=("$to")
    else
        # shellcheck disable=SC2015 # both must hold
        [[ "$FROM" =~ ^[0-9A-Za-z][0-9A-Za-z._/~^-]*$ ]] && from=$(git rev-parse --verify -q "$FROM^{commit}") || {
            echo "lint: no commit $FROM: a range needs the whole history, as fetch-depth 0 gives" >&2; exit 1
        }
        range=("$from..$to")
    fi
    # A shallow clone may hold the range whole: it fails when its history is cut inside the range,
    # or cut below FROM on a branch that left FROM's line, where what FROM's lost history would
    # exclude is linted. A cut in history neither reaches, such as another repository's commit
    # fetched at depth 1, does not matter.
    shallow=$(git rev-parse --git-path shallow)
    if [[ -s "$shallow" ]]; then
        inside=$(git rev-list "${range[@]}")
        below=
        if [[ -n "${from:-}" ]] && ! git merge-base --is-ancestor "$from" "$to"; then below=$(git rev-list "$from"); fi
        while IFS= read -r cut; do
            if grep -qxF "$cut" <<< "$inside" || { [[ -n "$below" ]] && grep -qxF "$cut" <<< "$below"; }; then
                echo "lint: the history of the range is cut off: check out with fetch-depth 0" >&2; exit 1
            fi
        done < "$shallow"
    fi
    commits=$(git rev-list --reverse --no-merges "${range[@]}")
    n=0
    for c in $commits; do
        # without the " (#12)" that GitHub adds to a title as it squash-merges
        git log -1 --format=%B "$c" | sed -E '1s/ \(#[0-9]+\)$//' | "${commitlint[@]}" || {
            echo "lint: commit $c" >&2; exit 1
        }
        n=$((n + 1))
    done
    echo "lint: $n commits ok"
