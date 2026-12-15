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
    [[ -n "${FROM:-}" ]] || { echo "lint: give TITLE, or FROM (and TO) for a range" >&2; exit 1; }
    to=$(git rev-parse --verify -q "${TO:-HEAD}^{commit}") || { echo "lint: no commit ${TO:-HEAD}" >&2; exit 1; }
    range=("$to")
    # an all-zero FROM, as a branch's first push has, lints everything up to TO
    if git rev-parse --verify -q "$FROM^{commit}" >/dev/null; then range=("$FROM..$to"); fi
    n=0
    while IFS= read -r c; do
        git log -1 --format=%B "$c" | "${commitlint[@]}" || { echo "lint: commit $c" >&2; exit 1; }
        n=$((n + 1))
    done < <(git rev-list --reverse --no-merges "${range[@]}")
    echo "lint: $n commits ok"
