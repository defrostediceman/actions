# Readies rootless podman, which the runner must have: user namespaces allowed, cgroupfs & a file event log; under act, nothing
[group('runner')]
setup-podman:
    #!/usr/bin/env bash
    set -euo pipefail
    # It changes the host for every later job: only on a runner thrown away after one
    [[ "${RUNNER_ENVIRONMENT:-}" == github-hosted || "${ACT:-}" == true ]] \
        || { echo "setup-podman is for GitHub-hosted runners only" >&2; exit 1; }
    # under act, on the developer's host (its settings & podman config its own) or in a throwaway
    # container with no sudo, podman runs on its own defaults
    if [[ "${ACT:-}" != true ]]; then
        sudo sysctl -q kernel.apparmor_restrict_unprivileged_userns=0 \
            || echo "::warning::could not allow unprivileged user namespaces; rootless podman may fail"
        mkdir -p ~/.config/containers
        printf '[engine]\ncgroup_manager="cgroupfs"\nevents_logger="file"\n' > ~/.config/containers/containers.conf
    fi
    podman --version

# Installs PODMAN_VERSION from its static build, with its own helpers & runtime, over the runner's older
# podman, for sudo too. Without PODMAN_VERSION it is the one installed here before, or else the default of
# the setup-podman action. Under act it leaves the one that is there.
[group('runner')]
install-podman:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ "${ACT:-}" != true ]] || exit 0
    [[ "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] || { echo "install-podman is for GitHub-hosted runners only" >&2; exit 1; }
    # the drop-in is written below: this job chose one before
    version=${PODMAN_VERSION:-}
    if [[ -z "$version" && -e /etc/containers/containers.conf.d/99-setup-podman.conf ]]; then
        version=$(/usr/local/bin/podman version --format '{{{{.Client.Version}}')
    fi
    version=${version:-$(sed -n 's/^    default: //p' "{{ source_directory() }}/../setup-podman/action.yaml")}
    # each was checked against the build's OpenPGP signature when it was pinned
    case "$version-$(uname -m)" in
        5.8.11-x86_64) arch=amd64 sum=52803062a9669ac11c2ab4666bc9ec84c53b940e0228c8a651ecf9926ec16486 ;;
        5.8.11-aarch64) arch=arm64 sum=22cc129e8dc29d0c6b27fe546beb1819d5af7b7f31de94f141c9c8fe74bff5ea ;;
        6.2.1-x86_64) arch=amd64 sum=e95435d3ad37be41ec00a6b10ea5063563c9f8b485da47fbb1cbc21eb102464f ;;
        6.2.1-aarch64) arch=arm64 sum=8379c337701ec827bc86916478ba8953aca9992d0a08bc6b85a9de72e352f857 ;;
        *) echo "::error::setup-podman: no podman $version pinned for $(uname -m)"; exit 1 ;;
    esac
    # again in one job: its containers may be running, so its locks are left alone
    installed() { [[ $("$@" /usr/local/bin/podman version --format '{{{{.Client.Version}}' 2>/dev/null) == "$version" ]]; }
    if installed env && installed sudo; then exit 0; fi
    # the older podman's running containers hold locks & storage that are redone below
    if command -v podman >/dev/null && [[ -n $(podman ps -q; sudo podman ps -q) ]]; then
        echo "::error::setup-podman: containers are running; put it before any step that uses podman"; exit 1
    fi
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    # not cached: a cache written by a job running untrusted code could reach one holding secrets
    curl -fsSL --proto '=https' --retry 5 --retry-all-errors -o "$work/podman.tgz" \
        "https://github.com/mgoltzsche/podman-static/releases/download/v$version/podman-linux-$arch.tar.gz"
    echo "$sum  $work/podman.tgz" | sha256sum -c --quiet -
    # the running engine would write its locks again in its own layout
    sudo systemctl stop podman.socket podman.service 2>/dev/null || true
    # Only /usr/local, so that /etc/containers stays the runner's. Not its runc, which Docker would find
    # before its own, nor its fusermount3, which is not setuid as the runner's is.
    sudo tar -xzf "$work/podman.tgz" -C /usr/local --strip-components=3 --no-same-owner --no-overwrite-dir \
        --exclude='*/bin/runc' --exclude='*/bin/fusermount3' "podman-linux-$arch/usr/local"
    # Read after the runner's own, which may name an older crun by path, or iptables, which podman 6 has not
    sudo install -D -m 0644 /dev/stdin /etc/containers/containers.conf.d/99-setup-podman.conf \
        <<< $'[engine]\nruntime = "crun"\n[engine.runtimes]\ncrun = ["/usr/local/bin/crun"]\n[network]\nfirewall_driver = "nftables"'
    # Docker drops what is forwarded unless iptables rules allow it, which nftables rules cannot undo:
    # root's containers would have no network
    sudo iptables -P FORWARD ACCEPT
    # The runner's sudo keeps XDG_RUNTIME_DIR, so root's crun may make this first, as its own, & the
    # runner's could then not write there
    sudo install -d -m 0700 -o "$(id -u)" -g "$(id -g)" "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/crun"
    hash -r
    # podman 6 takes the storage the runner's /etc names, root's, for other users too
    if [[ "$version" == 6.* ]]; then
        sudo install -D -m 0644 /dev/stdin /etc/containers/storage.rootless.conf.d/99-setup-podman.conf <<'SH'
    [storage]
    driver = "overlay"
    graphroot = "$HOME/.local/share/containers/storage"
    runroot = "/run/user/$UID/containers"
    SH
    fi
    # Locks the older podman made can open & still never unlock, as the two C libraries differ
    sudo rm -f /dev/shm/libpod_lock "/dev/shm/libpod_rootless_lock_$(id -u)"
    sudo podman system renumber
    podman system renumber
    sudo systemctl daemon-reload
    sudo systemctl start podman.socket
    for as in "sudo" ""; do
        got=$($as podman version --format '{{{{.Client.Version}}')
        [[ "$got" == "$version" ]] || { echo "::error::setup-podman: ${as:-the runner}'s podman is $got, not $version"; exit 1; }
    done
