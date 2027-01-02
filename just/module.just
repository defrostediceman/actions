# Kernel modules, signed for Secure Boot before they are packed into an image

# The end of a signed module: the kernel's magic string, after a 12-byte module_signature whose last 4 bytes are
# the length of the PKCS#7 signature before it, big-endian. For the bash of a recipe: sigtail FILE prints that
# length, or nothing for a module with no signature.
_module_sigtail := '''
    sigtail() {
        local size magic
        size=$(stat -c %s "$1")
        (( size > 40 )) || return 0
        magic=$(tail -c 28 "$1" | tr -d "\0")
        [[ $magic == "~Module signature appended~" ]] || return 0
        echo $(( 0x$(tail -c 32 "$1" | head -c 4 | od -An -tx1 | tr -d " \n") ))
    }
'''

# Signs every kernel module, *.ko, under DIR with MODULE_SIGNING_KEY, a PEM private key, & its certificate, the
# file MODULE_CERT (PEM or DER, such as a MOK's), using the kernel's own sign-file & SHA-256: a signature already
# there is replaced. Each is then checked: one signature, which the certificate verifies over the rest. A
# compressed module is refused: sign it before compressing. MODULE_SIGN_TEST=1 signs with a key made for the run
# instead, for dry runs & act, & refuses any tag, under act too; its certificate (DER) is the output `cert`. Run it in a
# job of the tag-only release environment, before ext-build packs the modules: ext-build refuses unsigned ones.
[group('ext')]
[positional-arguments]
module-sign dir:
    #!/usr/bin/env bash
    set -euo pipefail
    fail() {
        echo "module-sign: $*" >&2; exit 1
    }
    dir=$(realpath -e -- "$1")
    [[ -d $dir ]] || fail "not a directory: $1"
    keys=$(mktemp -d)
    trap 'rm -rf -- "$keys"' EXIT
    mounts=(-v "$dir:/tree" -v "$keys:/keys")
    test=false
    if [[ "${MODULE_SIGN_TEST:-}" == 1 ]]; then
        if [[ "${GITHUB_REF:-}" == refs/tags/* || "${GITHUB_REF_TYPE:-}" == tag ]]; then
            fail "test signing refused on the tag ${GITHUB_REF#refs/tags/}, under act too"
        fi
        echo "module-sign: signing with a key made for the run: no machine trusts it" >&2
        test=true
        certdir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/module-test-cert.XXXXXX")
        mounts+=(-v "$certdir:/cert")
    else
        [[ -n "${MODULE_SIGNING_KEY:-}" ]] || fail "MODULE_SIGNING_KEY is not set"
        [[ -n "${MODULE_CERT:-}" ]] || fail "MODULE_CERT, the certificate's file, is not set"
        cert=$(realpath -e -- "$MODULE_CERT")
        mounts+=(-v "$cert:/cert/given:ro")
    fi
    image=$("{{ just_executable() }}" --justfile "{{ justfile() }}" _tools-image ext)
    podman run --rm --network=none --security-opt label=disable "${mounts[@]}" -e MODULE_SIGNING_KEY -e TEST="$test" "$image" bash -euo pipefail -c '
        fail() { echo "module-sign: $*" >&2; exit 1; }
        {{ _module_sigtail }}
        if [[ $TEST == true ]]; then
            openssl req -quiet -new -x509 -newkey rsa:4096 -nodes -keyout /keys/key.pem -outform DER -out /cert/cert.der -days 1 \
                -subj "/CN=module-sign test" -addext "extendedKeyUsage=codeSigning" 2>/dev/null
            cert=/cert/cert.der
        else
            (umask 077 && printf "%s\n" "$MODULE_SIGNING_KEY" > /keys/key.pem)
            cert=/cert/given
        fi
        unset MODULE_SIGNING_KEY
        openssl x509 -inform PEM -in "$cert" -out /keys/cert.pem 2>/dev/null || openssl x509 -inform DER -in "$cert" -out /keys/cert.pem 2>/dev/null \
            || fail "MODULE_CERT is no certificate, PEM or DER"
        [[ $(openssl pkey -in /keys/key.pem -pubout 2>/dev/null) == "$(openssl x509 -in /keys/cert.pem -noout -pubkey)" ]] \
            || fail "MODULE_SIGNING_KEY is not the key of the certificate"
        packed=$(cd /tree && find . -type f \( -name "*.ko.xz" -o -name "*.ko.zst" -o -name "*.ko.gz" \) -printf "/%P\n" | head -5)
        [[ -z $packed ]] || fail "compressed modules, which are signed before they are compressed: $(echo $packed)"
        mapfile -t mods < <(cd /tree && find . -type f -name "*.ko" -printf "%P\n" | LC_ALL=C sort)
        (( ${#mods[@]} )) || fail "no kernel modules (*.ko) in the directory"
        for m in "${mods[@]}"; do
            f=/tree/$m
            # a signature already there is replaced
            n=$(sigtail "$f")
            [[ -z $n ]] || truncate -s $(( $(stat -c %s "$f") - n - 40 )) "$f"
            [[ -z $(sigtail "$f") ]] || fail "/$m has more than one signature"
            cp "$f" /keys/content
            sign-file sha256 /keys/key.pem /keys/cert.pem "$f"
            n=$(sigtail "$f")
            [[ -n $n ]] || fail "/$m is not signed"
            size=$(stat -c %s "$f")
            [[ $(( size - n - 40 )) == $(stat -c %s /keys/content) ]] || fail "/$m: the signature is not where it should be"
            head -c $(( size - 40 )) "$f" | tail -c "$n" > /keys/sig.der
            cmp -s <(head -c $(( size - n - 40 )) "$f") /keys/content || fail "/$m changed beyond its signature"
            openssl cms -verify -binary -inform DER -in /keys/sig.der -content /keys/content -certfile /keys/cert.pem -nointern \
                -noverify -purpose any -out /dev/null 2>/dev/null || fail "/$m: the signature does not verify with the certificate"
        done
        rm -f /keys/key.pem
        echo "module-sign: ${#mods[@]} modules signed by $(openssl x509 -in /keys/cert.pem -noout -subject)"'
    if [[ $test == true ]]; then
        echo "module-sign: the certificate is $certdir/cert.der"
        [[ -z ${GITHUB_OUTPUT:-} ]] || echo "cert=$certdir/cert.der" >> "$GITHUB_OUTPUT"
    else
        [[ -z ${GITHUB_OUTPUT:-} ]] || echo "cert=$cert" >> "$GITHUB_OUTPUT"
    fi
