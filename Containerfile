# Image pins read by the shared recipes; Dependabot keeps them current.
FROM docker.io/commitlint/commitlint:21.3.0@sha256:62fd292ea9765218ae76b2db37d61d58b97ed11f1e15bc75d5419376e051ac5a AS commitlint
FROM registry.fedoraproject.org/fedora:45@sha256:dc4565da9a995282fb0de7fbb78f1d7b6d1c7c50289019a3e4a1a7dc6c8145a0 AS fedora

# Built locally by the sysext recipe, once per change of this file: the tools that make an image
FROM fedora AS sysext
RUN dnf -q install -y squashfs-tools selinux-policy-targeted libselinux-utils cpio rpm >/dev/null 2>&1 && dnf clean all
