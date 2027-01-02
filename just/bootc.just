# Bootc images: a built one is split into layers, then sealed with a UKI. Both take a local image, with the podman of whoever runs them:
# root's under sudo. PODMAN_ARGS are more options for podman, such as --memory 8g

chunkah := "quay.io/coreos/chunkah:v0.7.1@sha256:71e593421c5de7dcc7c8c5c50e98d3bac572055a76f399f61a491d123c20a523"

# Splits the local image IMAGE into layers by package, in place, so that an update downloads only the packages that changed. Fewer than
# MIN_LAYERS, 64, is a mistake. The build has to export SOURCE_DATE_EPOCH=0, or files written by it hold its time, & are new each time
[group('bootc')]
chunk:
    #!/usr/bin/env bash
    set -euo pipefail
    built=${IMAGE:?the local image to split}
    # shellcheck disable=SC2206 # a list of words
    args=(--security-opt label=disable ${PODMAN_ARGS:-})
    work=$(mktemp -d "${TMPDIR:-/var/tmp}/chunk.XXXXXX")
    trap 'rm -rf -- "$work"' EXIT
    # what has to stay: the config, & the mode, owner, size, link target & capabilities of every file
    # but not of / itself: chunkah doesn't keep it, & bootc gives / those of /usr
    show() {
        podman image inspect "$1" | jq '.[0] | .Architecture, .Config'
        podman run --rm "${args[@]}" --network=none --mount "type=image,src=$1,dst=/image" --entrypoint bash {{ chunkah }} -euo pipefail -c '
            cd /image
            find . -mindepth 1 -type d -printf "%M %U:%G %p\n" -o -printf "%M %U:%G %s %p %l\n" | LC_ALL=C sort
            getcap -r . | LC_ALL=C sort'
    }
    show "$built" > "$work/before"
    podman image inspect "$built" > "$work/config.json"
    # Each layer also holds the folders its files are in, so a new time of /usr/lib would make most layers new. With fewer layers than
    # packages, some share one, & a package more or less regroups them. podman mounts no more than 500
    podman run --rm "${args[@]}" --network=none --mount "type=image,src=$built,dst=/image,rw=true" -v "$work:/work" --entrypoint bash {{ chunkah }} -euo pipefail -c '
        find /image -type d -exec touch -d @0 {} +
        chunkah build --rootfs /image --config /work/config.json --source-date-epoch 0 --max-layers 400 --output oci-archive:/work/image.tar'
    new=$(podman load -qi "$work/image.tar")
    new=${new##* }
    show "$new" > "$work/after"
    diff "$work/before" "$work/after" >&2 || {
        echo "chunk: more than times changed in $built, above" >&2; exit 1
    }
    layers=$(podman image inspect "$new" | jq '.[0].RootFS.Layers | length')
    ((layers >= ${MIN_LAYERS:-64})) || {
        echo "chunk: only $layers layers of $built" >&2; exit 1
    }
    # systemd does its work after an update, such as ldconfig, only if /usr is newer than before
    printf '%s\n' "FROM $new" "RUN touch /usr" | podman build "${args[@]}" --no-cache -q -t "$built" - > /dev/null
    echo "chunk: $built has $layers layers & one with the time of /usr"

# Makes the image OUT of the local image IMAGE: the same with a UKI, its kernel, initramfs & command line in one file. seal/Containerfile has
# the steps. The command line holds the digest of all files. A file without fs-verity is refused when it starts, unless
# ALLOW_MISSING_VERITY=1. UKIFY_ARGS are more options for ukify, which finds the image's files in /target.
# Signed, if these are set: SECUREBOOT_KEY, a PEM private key, with SECUREBOOT_CERT, the file of its PEM certificate; PCR_KEY, a PEM
# private key for the UKI's PCR 11, with PCR_PUBLIC_KEY, the file of its public key
[group('bootc')]
seal:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${IMAGE:?the local image to seal}" "${OUT:?the name of the sealed image}"
    work=$(mktemp -d "${TMPDIR:-/var/tmp}/seal.XXXXXX")
    trap 'rm -rf -- "$work"' EXIT
    secrets=()
    # its two halves: pair KEY FILE, both the names of variables
    pair() {
        [[ -n ${!1:-}${!2:-} ]] || return 0
        [[ -n ${!1:-} && -n ${!2:-} ]] || {
            echo "seal: $1 & $2 go together" >&2; exit 1
        }
        # a file that this deletes: podman leaves one behind for a secret that is a variable. With no type it would take the variable $2
        (umask 077 && printf '%s\n' "${!1}" > "$work/$1")
        secrets+=(--secret "id=$1,type=file,src=$work/$1" --secret "id=$2,type=file,src=${!2}")
    }
    pair SECUREBOOT_KEY SECUREBOOT_CERT
    pair PCR_KEY PCR_PUBLIC_KEY
    # NOW, as podman does not see that a key changed, & would take the UKI it made with the last one
    # shellcheck disable=SC2086 # a list of words
    podman build --pull=never --security-opt label=disable ${PODMAN_ARGS:-} ${secrets[@]+"${secrets[@]}"} --build-arg "IMAGE=$IMAGE" --build-arg "NOW=$(date +%s)" \
        --build-arg "ALLOW_MISSING_VERITY=${ALLOW_MISSING_VERITY:-}" --build-arg "UKIFY_ARGS=${UKIFY_ARGS:-}" --iidfile "$work/id" "{{ source_directory() }}/../seal"
    env TOOLS="$IMAGE" IMAGE="$(< "$work/id")" "{{ just_executable() }}" --justfile "{{ justfile() }}" --working-directory . seal-check
    podman tag "$(< "$work/id")" "$OUT"
    echo "seal: $OUT"

# Is the local image IMAGE sealed as it should be? Its files have the digest in the UKI's command line, it asks for fs-verity unless
# ALLOW_MISSING_VERITY=1, & the UKI is signed for SECUREBOOT_CERT & PCR_PUBLIC_KEY, if they are set. The tools come from IMAGE, or from TOOLS
[group('bootc')]
seal-check:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${IMAGE:?the local image to check}"
    # shellcheck disable=SC2206 # a list of words
    args=(--security-opt label=disable ${PODMAN_ARGS:-})
    tools=$(podman build -q --pull=never "${args[@]}" --target tools --build-arg "IMAGE=${TOOLS:-$IMAGE}" "{{ source_directory() }}/../seal")
    [[ -z ${SECUREBOOT_CERT:-} ]] || args+=(-v "$(realpath "$SECUREBOOT_CERT"):/cert.pem:ro")
    [[ -z ${PCR_PUBLIC_KEY:-} ]] || args+=(-v "$(realpath "$PCR_PUBLIC_KEY"):/pcr.pem:ro")
    podman run --rm "${args[@]}" --network=none --mount "type=image,src=$IMAGE,dst=/target" "$tools" bash -euo pipefail -c '
        stop() { echo "seal-check: $*" >&2; exit 1; }
        shopt -s nullglob
        uki=(/target/boot/EFI/Linux/*.efi)
        (( ${#uki[@]} == 1 )) || stop "${#uki[@]} UKIs in /boot/EFI/Linux, not one"
        line=$(ukify inspect "${uki[0]}" --section .cmdline:text | tail -n 1)
        echo "seal-check: the command line:$line"
        # composefs.digest=v1-sha512-12:DIGEST, composefs=DIGEST or both, with a ? after the = if a file may have no fs-verity
        found=
        read -ra words <<< "$line"
        for a in "${words[@]}"; do
            case $a in
                composefs.digest=*) version=v1 ;;
                composefs=*) version=v2 ;;
                *) continue ;;
            esac
            found=1 loose=
            [[ $a != *=\?* ]] || loose=1
            [[ $loose == "$1" ]] || stop "${loose:+not }strict, which is not what was asked for: $a"
            digest=$(bootc container compute-composefs-digest --erofs-version $version /target)
            [[ $digest =~ ^[0-9a-f]{64,128}$ && ${a##*[=:?]} == "$digest" ]] || stop "the files have the digest $digest, & not that of the UKI: $a"
        done
        [[ -n $found ]] || stop "no digest in the command line"
        if [[ -e /cert.pem ]]; then
            sbverify --cert /cert.pem "${uki[0]}" > /dev/null || stop "the UKI is not signed for this certificate"
        fi
        if [[ -e /pcr.pem ]]; then
            [[ $(ukify inspect "${uki[0]}" --json=short | jq -r ".\".pcrpkey\".text") == "$(< /pcr.pem)" ]] || stop "another public key for PCR 11"
            ukify inspect "${uki[0]}" --json=short | jq -e ".\".pcrsig\".text" > /dev/null || stop "PCR 11 is not signed"
        fi
        echo "seal-check: the digest is right"' - "${ALLOW_MISSING_VERITY:-}"
