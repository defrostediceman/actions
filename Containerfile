# Pins for the shared recipes; Renovate keeps them current.
FROM docker.io/commitlint/commitlint:21.3.0@sha256:62fd292ea9765218ae76b2db37d61d58b97ed11f1e15bc75d5419376e051ac5a AS commitlint

FROM registry.fedoraproject.org/fedora:45@sha256:dc4565da9a995282fb0de7fbb78f1d7b6d1c7c50289019a3e4a1a7dc6c8145a0 AS fedora

FROM ghcr.io/sigstore/cosign/cosign:v3.1.6@sha256:7d08ec40d6f6fd9ced81a498c367ee6d4dd90d73218f58a791f78661bdbef769 AS cosign

# A registry for test-mkosi
FROM docker.io/library/registry:3.1.4@sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a AS registry

# The rpm-build recipe's tools, built locally
FROM fedora AS rpm
RUN <<EOF
set -e
dnf -q install -y --setopt=install_weak_deps=0 rpm-build >/dev/null 2>&1
dnf clean all
EOF

# The rpm-sign recipe's tools, built locally
FROM fedora AS rpm-sign
RUN <<EOF
set -e
dnf -q install -y rpm-sign sequoia-sq >/dev/null 2>&1
dnf clean all
EOF

# The module-sign recipe's tools, built locally
FROM fedora AS module-sign
# the kernel's own module signer, without the rest of kernel-devel
RUN <<'EOF'
set -euo pipefail
dnf -q install -y --setopt=install_weak_deps=False openssl diffutils findutils kernel-devel >/dev/null 2>&1
install -m 0755 /usr/src/kernels/*/scripts/sign-file /usr/local/bin/sign-file
dnf -q remove -y kernel-devel >/dev/null 2>&1
dnf clean all
{ sign-file 2>&1 || true; } | grep -q Usage
EOF
