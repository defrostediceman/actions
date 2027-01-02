# Deletes the large tools that GitHub puts on its runners & no build here uses: 14 GB or more. Under act, nothing
[group('runner')]
free-space:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ "${ACT:-}" != true ]] || exit 0
    # only on a runner thrown away after one job
    [[ "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] || {
        echo "free-space is for GitHub-hosted runners only" >&2; exit 1
    }
    df -h /
    # the folder of the tool cache stays, as actions such as setup-python download into it
    sudo rm -rf /opt/hostedtoolcache/* /opt/ghc /usr/local/.ghcup /usr/local/lib/android /usr/share/dotnet /usr/share/swift
    df -h /

# Readies rootless podman, which the runner must have: user namespaces & bwrap allowed, cgroupfs & a file event log; under act, nothing
[group('runner')]
setup-podman:
    #!/usr/bin/env bash
    set -euo pipefail
    # It changes the host for every later job: only on a runner thrown away after one
    [[ "${RUNNER_ENVIRONMENT:-}" == github-hosted || "${ACT:-}" == true ]] || {
        echo "setup-podman is for GitHub-hosted runners only" >&2; exit 1
    }
    # under act, on the developer's host (its settings & podman config its own) or in a throwaway
    # container with no sudo, podman runs on its own defaults
    if [[ "${ACT:-}" != true ]]; then
        sudo sysctl -q kernel.apparmor_restrict_unprivileged_userns=0 ||
            echo "::warning::could not allow unprivileged user namespaces; rootless podman may fail"
        # Ubuntu 26.04 takes every capability from what bwrap starts, in containers too: rpm-ostree's image builds need them
        bwrap=/etc/apparmor.d/bwrap-userns-restrict
        [[ ! -f "$bwrap" ]] || sudo apparmor_parser -R "$bwrap" ||
            echo "::warning::could not lift AppArmor's limits on bwrap; image builds may fail"
        mkdir -p ~/.config/containers
        printf '[engine]\ncgroup_manager="cgroupfs"\nevents_logger="file"\n' > ~/.config/containers/containers.conf
    fi
    podman --version

# Installs podman PODMAN_VERSION, 5 or 6, from its static build, with its own helpers & runtime, over the runner's older
# podman, for sudo too. Without PODMAN_VERSION it is the one installed here before, or else the default of
# the setup-podman action. Under act it leaves the one that is there.
[group('runner')]
install-podman:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ "${ACT:-}" != true ]] || exit 0
    [[ "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] || {
        echo "install-podman is for GitHub-hosted runners only" >&2; exit 1
    }
    # written last, so there only once an install was whole: the version this job chose before
    stamp=/usr/local/share/setup-podman/version
    major=${PODMAN_VERSION:-}
    if [[ -z "$major" && -f "$stamp" ]]; then major=$(cut -d. -f1 "$stamp"); fi
    action="{{ source_directory() }}/../setup-podman"
    major=${major:-$(sed -n 's/^    default: "\(.*\)"$/\1/p' "$action/action.yaml")}
    [[ "$major" =~ ^[0-9]+$ && -f "$action/$major/Containerfile" ]] || {
        echo "::error::setup-podman: no podman $major; there is $(cd "$action" && echo [0-9]*)"; exit 1
    }
    image=$(sed -n 's/^FROM //p' "$action/$major/Containerfile")
    [[ "$image" =~ ^[a-z./-]+:([0-9.]+)@sha256:[0-9a-f]{64}$ ]] || {
        echo "::error::setup-podman: podman $major is not pinned by version & digest: $image"; exit 1
    }
    version=${BASH_REMATCH[1]}
    # again in one job: its containers may be running, so its locks are left alone
    if [[ -f "$stamp" && $(< "$stamp") == "$version" ]]; then exit 0; fi
    # the older podman's running containers hold locks & storage that are redone below
    if command -v podman > /dev/null && [[ -n $(
        podman ps -q
        sudo podman ps -q
    ) ]]; then
        echo "::error::setup-podman: containers are running; put it before any step that uses podman"; exit 1
    fi
    # With Docker, which checks the digest & leaves the older podman's storage alone. Not cached: a cache
    # written by a job running untrusted code could reach one holding secrets.
    unset DOCKER_HOST DOCKER_CONTEXT DOCKER_DEFAULT_PLATFORM
    for try in 1 2 3 4 5; do
        ! docker pull -q "$image" > /dev/null || break
        ((try < 5)) || {
            echo "::error::setup-podman: could not pull $image"; exit 1
        }
        sleep $((try * 5))
    done
    container=$(docker create "$image")
    trap 'docker rm "$container" >/dev/null || true; docker rmi "$image" >/dev/null || true' EXIT
    sudo rm -f "$stamp"
    # the running engine would write its locks again in its own layout
    sudo systemctl stop podman.socket podman.service 2> /dev/null || true
    # Only /usr/local, so that /etc/containers stays the runner's. Not its runc, which Docker would find
    # before its own, nor its fusermount3, which is not setuid as the runner's is.
    docker cp "$container:/usr/local/." - | sudo tar -x -C /usr/local --no-same-owner --no-overwrite-dir \
        --exclude='*/runc' --exclude='*/fusermount3'
    # The image has no units, & the runner's name its own podman
    for unit in /usr/lib/systemd/{system,user}/podman*.service; do
        [[ ! -f "$unit" ]] || sed 's#/usr/bin/podman#/usr/local/bin/podman#g' "$unit" | sudo install -D -m 0644 /dev/stdin "/usr/local/lib/${unit#/usr/lib/}"
    done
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
    if ((major >= 6)); then
        sudo install -D -m 0644 /dev/stdin /etc/containers/storage.rootless.conf.d/99-setup-podman.conf << 'SH'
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
        [[ "$got" == "$version" ]] || {
            echo "::error::setup-podman: ${as:-the runner}'s podman is $got, not $version"; exit 1
        }
    done
    sudo install -D -m 0644 /dev/stdin "$stamp" <<< "$version"
