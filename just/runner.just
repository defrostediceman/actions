# Readies rootless podman, which the runner must have: user namespaces allowed, cgroupfs & a file event log
[group('runner')]
setup-podman:
    #!/usr/bin/env bash
    set -euo pipefail
    # It changes the host for every later job: only on a runner thrown away after one
    [[ "${RUNNER_ENVIRONMENT:-}" == github-hosted || "${ACT:-}" == true ]] \
        || { echo "setup-podman is for GitHub-hosted runners only" >&2; exit 1; }
    # act runs on a developer's machine, whose settings & podman config are its own
    if [[ "${ACT:-}" != true ]]; then
        sudo sysctl -q kernel.apparmor_restrict_unprivileged_userns=0 \
            || echo "::warning::could not allow unprivileged user namespaces; rootless podman may fail"
        mkdir -p ~/.config/containers
        printf '[engine]\ncgroup_manager="cgroupfs"\nevents_logger="file"\n' > ~/.config/containers/containers.conf
    fi
    podman --version
