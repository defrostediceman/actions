fedora_image := shell(_pin, source_directory() / "../Containerfile", "fedora")
rpm_key := source_directory() / "../RPM-GPG-KEY-defrostediceman"

# Signs every RPM in DIR with the shared post-quantum key, RPM_SIGNING_KEY, as rpm 6's v6
# signatures, then checks each against the published RPM-GPG-KEY-defrostediceman: a key that is
# not its private half fails. RPM_SIGN_TEST=1 signs with a key made for the run instead, checked
# against that key's public half, for dry runs & act. It readies podman first, so it runs only
# where setup-podman does.
[group('rpm')]
[positional-arguments]
rpm-sign dir:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(realpath -e -- "$1")
    shopt -s nullglob
    rpms=("$dir"/*.rpm)
    (( ${#rpms[@]} )) || { echo "rpm-sign: no RPMs in $1" >&2; exit 1; }
    keys=$(mktemp -d)
    trap 'rm -rf -- "$keys"' EXIT
    test=false
    if [[ "${RPM_SIGN_TEST:-}" == 1 ]]; then
        # a release signed with a key made for the run could be checked by no one
        if [[ "${GITHUB_REF:-}" == refs/tags/v* && "${ACT:-}" != true ]]; then
            echo "rpm-sign: test signing refused for the release of ${GITHUB_REF#refs/tags/}" >&2; exit 1
        fi
        echo "rpm-sign: signing with a key made for the run: these RPMs verify with no published key" >&2
        test=true
    else
        [[ -n "${RPM_SIGNING_KEY:-}" ]] || { echo "rpm-sign: RPM_SIGNING_KEY is not set" >&2; exit 1; }
        (umask 077 && printf '%s\n' "$RPM_SIGNING_KEY" > "$keys/private")
        cp -- "{{ rpm_key }}" "$keys/public"
    fi
    # label=disable, not :z, which would relabel the caller's files
    podman run --rm --security-opt label=disable -e TEST="$test" -v "$dir:/rpms" -v "$keys:/keys" \
        {{ fedora_image }} bash -euo pipefail -c '
        dnf -q install -y rpm-sign sequoia-sq >/dev/null
        export HOME=$(mktemp -d)
        fingerprint() { sq inspect "$1" 2>/dev/null | sed -n "s/^ *Fingerprint: *//p" | head -1; }
        if [[ $TEST == true ]]; then
            sq key generate --batch --own-key --without-password --profile rfc9580 --cipher-suite mldsa65-ed25519 \
                --can-sign --cannot-encrypt --cannot-authenticate --name "rpm-sign test" --expiration 1d \
                --output /keys/private --rev-cert "$HOME/rev"
            sq key delete --cert-file /keys/private --output /keys/public
        fi
        want=$(fingerprint /keys/public)
        [[ -n $want ]] || { echo "rpm-sign: the public key is no OpenPGP certificate" >&2; exit 1; }
        [[ $(fingerprint /keys/private) == "$want" ]] \
            || { echo "rpm-sign: RPM_SIGNING_KEY is not the key of RPM-GPG-KEY-defrostediceman" >&2; exit 1; }
        sq key import /keys/private >/dev/null
        # --resign drops any signature already there, so only this key signs
        rpmsign --rpmv6 --define "_openpgp_sign sq" --define "_openpgp_sign_id $want" --resign /rpms/*.rpm >/dev/null
        rpmkeys --import /keys/public
        for r in /rpms/*.rpm; do
            out=$(rpmkeys --checksig "$r") || true
            [[ $out == *": digests signatures OK" ]] || { echo "rpm-sign: $out" >&2; exit 1; }
            # the only signatures: v6, by this post-quantum key; no v3 or v4 header signature
            sigs=$(rpm -qp --nosignature --qf "[%{OPENPGP:pgpsig}\n]" "$r")
            legacy=$(rpm -qp --nosignature --qf "%{RSAHEADER:pgpsig}%{DSAHEADER:pgpsig}" "$r")
            [[ -n $sigs && $legacy == "(none)(none)" ]] && ! grep -qv "^ML-DSA-65+Ed25519/" <<<"$sigs" \
                || { echo "rpm-sign: $r has other signatures: $sigs $legacy" >&2; exit 1; }
        done
        echo "rpm-sign: $(ls /rpms/*.rpm | wc -l) RPMs signed by $want"'

# Fails unless every RPM in DIR is signed by the published RPM-GPG-KEY-defrostediceman
[group('rpm')]
[positional-arguments]
rpm-verify dir:
    #!/usr/bin/env bash
    set -euo pipefail
    dir=$(realpath -e -- "$1")
    podman run --rm --network=none --security-opt label=disable -v "$dir:/rpms:ro" -v "{{ rpm_key }}:/key:ro" {{ fedora_image }} bash -euo pipefail -c '
        rpmkeys --import /key
        shopt -s failglob
        for r in /rpms/*.rpm; do
            # an unsigned RPM has digests that are OK, & no signature
            out=$(rpmkeys --checksig "$r") || true
            [[ $out == *": digests signatures OK" ]] || { echo "rpm-verify: not signed by the published key: $out" >&2; exit 1; }
        done
        echo "rpm-verify: $(ls /rpms/*.rpm | wc -l) RPMs signed by the published key"'
