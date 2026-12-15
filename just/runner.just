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
