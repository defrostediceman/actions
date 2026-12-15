# Rootless podman on a GitHub Ubuntu runner: user namespaces allowed, cgroupfs & a file event log
[group('runner')]
setup-podman:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ "${CI:-}" == true ]] || { echo "setup-podman is for CI runners only" >&2; exit 1; }
    # act runs in a container that has neither
    if [[ "${ACT:-}" != true ]]; then
        sudo sysctl -q kernel.apparmor_restrict_unprivileged_userns=0 2>/dev/null || true
    fi
    mkdir -p ~/.config/containers
    printf '[engine]\ncgroup_manager="cgroupfs"\nevents_logger="file"\n' > ~/.config/containers/containers.conf
    podman --version
