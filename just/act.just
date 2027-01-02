act_version := "v0.2.99"

# Runs a workflow of this repository under nektos/act, on this host, as CI would: JOB (all, list
# or a job id) of WORKFLOW for EVENT (pull_request against origin/main, or push). It runs a clean
# clone with the tracked edits, so what is committed & changed is tested and untracked files are
# not, with a throwaway HOME and no secrets. Cross-job artifacts stay in the run's directory.
# ACTIONS=<path> runs a local copy of defrostediceman/actions in place of its main. The steps run as
# you, on this host: run only branches you trust.
[group('act')]
[positional-arguments]
act job="all" workflow=".github/workflows/ci.yaml" event="pull_request":
    #!/usr/bin/env bash
    set -euo pipefail
    job=$1 workflow=$2 event=$3
    case $job in
        all) select=() ;;
        list) select=(--list) ;;
        *)
            [[ "$job" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]] || {
                echo "act: no job named $job" >&2; exit 2
            }
            select=(-j "$job")
            ;;
    esac
    [[ "$event" =~ ^(pull_request|push)$ ]] || {
        echo "act: event is pull_request or push" >&2; exit 2
    }
    [[ "$(uname -s)" == Linux ]] || {
        echo "act: needs a Linux host" >&2; exit 2
    }
    command -v podman > /dev/null || {
        echo "act: needs podman" >&2; exit 2
    }
    # shellcheck disable=SC2015 # all of it must hold
    [[ "$workflow" != /* && "$workflow" != *..* ]] && git ls-files --error-unmatch -- "$workflow" > /dev/null 2>&1 || {
        echo "act: no tracked workflow $workflow in this repository" >&2; exit 2
    }
    actions=
    if [[ -n "${ACTIONS:-}" ]]; then
        actions=$(realpath -e -- "$ACTIONS") && [[ -f "$actions/just/act.just" ]] || {
            echo "act: ACTIONS=$ACTIONS is no copy of defrostediceman/actions" >&2; exit 2
        }
    fi
    head=$(git rev-parse --verify HEAD)
    base=$(git rev-parse --verify -q 'origin/main^{commit}') || {
        echo "act: fetch origin/main first" >&2; exit 2
    }

    # the pinned act, hash-checked, kept outside the repository
    case $(uname -m) in
        x86_64) arch=x86_64 sum=244abf6b011257ae959be907d618a8243863991020190c9107e151b545e32cdd ;;
        aarch64 | arm64) arch=arm64 sum=e7544abd0d74a06fd63a158a45c0f935c54a3f8759bf4c615034b1eb66d3a950 ;;
        *)
            echo "act: no act for $(uname -m)" >&2; exit 2
            ;;
    esac
    cache=${XDG_CACHE_HOME:-$HOME/.cache}/defrostediceman-actions
    act=$cache/act-{{ act_version }}-$arch
    work=$(mktemp -d "${TMPDIR:-/tmp}/act.XXXXXXXX")
    # a container may leave files owned by another of your subordinate ids
    trap 'rm -rf -- "$work" 2>/dev/null || podman unshare rm -rf -- "$work"' EXIT
    if [[ ! -x "$act" ]]; then
        echo "act: fetching nektos/act {{ act_version }} for $arch"
        curl -fsSL --retry 3 -o "$work/act.tgz" \
            "https://github.com/nektos/act/releases/download/{{ act_version }}/act_Linux_$arch.tar.gz"
        echo "$sum  $work/act.tgz" | sha256sum -c --quiet -
        tar -xzf "$work/act.tgz" -C "$work" act
        mkdir -p "$cache"
        install -m 0755 "$work/act" "$act"
    fi

    git clone -q --no-hardlinks . "$work/repo"
    # act takes the repository's name from origin
    origin=$(git remote get-url origin 2> /dev/null) || {
        echo "act: needs an origin remote, as on GitHub" >&2; exit 2
    }
    git -C "$work/repo" remote set-url origin "$origin"
    # origin's branches as this repository last fetched them, not its local branches, which the clone
    # took for origin's
    git -C "$work/repo" for-each-ref --format='delete %(refname)' refs/remotes/origin | git -C "$work/repo" update-ref --no-deref --stdin
    git -C "$work/repo" -c maintenance.auto=false fetch -q "$PWD" '+refs/remotes/origin/*:refs/remotes/origin/*'
    # act copies files only, for actions/checkout: with every ref packed, as git does itself once
    # there are many, .git/refs is an empty directory it leaves out, & git then finds no repository.
    # One loose ref keeps it
    git -C "$work/repo" update-ref refs/act/source HEAD
    git diff --binary --no-color --no-ext-diff --no-textconv --src-prefix=a/ --dst-prefix=b/ "$head" |
        git -C "$work/repo" apply --index --allow-empty --whitespace=nowarn
    if [[ "$event" == pull_request ]]; then
        printf '{"pull_request":{"title":"%s","base":{"ref":"main","sha":"%s"},"head":{"ref":"local","sha":"%s"}}}\n' \
            "$(git log -1 --format=%s "$head" | tr -d '\000-\037' | sed 's/[\\"]/\\&/g')" "$base" "$head" > "$work/event.json"
    else
        printf '{"ref":"refs/heads/main","before":"%s","after":"%s"}\n' "$base" "$head" > "$work/event.json"
    fi
    printf 'act: %s of %s for %s, at %.10s with tracked edits, against origin/main %.10s\n' \
        "$job" "$workflow" "$event" "$head" "$base"
    mkdir "$work/home" "$work/artifacts"
    # every job runs on this host's architecture, whatever its label says
    if grep -Eq -- 'ubuntu-[0-9.]+-arm' "$workflow" && [[ "$arch" != arm64 ]]; then
        echo "act: warning: the arm jobs run on this x86_64 host, so they prove nothing about arm" >&2
    elif grep -Eq -- 'ubuntu-(latest|[0-9.]+)([^-]|$)' "$workflow" && [[ "$arch" == arm64 ]]; then
        echo "act: warning: the x86_64 jobs run on this arm64 host, so they prove nothing about x86_64" >&2
    fi
    cd "$work/repo"
    # act's artifact server listens on one port by default, so two runs on a host would collide:
    # a port each, from below the range the kernel hands out
    for _ in {1..50}; do
        port=$((20000 + RANDOM % 12000))
        (exec 3<> "/dev/tcp/127.0.0.1/$port") 2> /dev/null || break
        port=
    done
    [[ -n "$port" ]] || {
        echo "act: found no free port for its artifact server" >&2; exit 1
    }
    # the shared actions as they are in a local copy, not on GitHub: ACTIONS, or this clone when it
    # is the actions repository itself
    if [[ -z "$actions" && "$(git remote get-url origin 2> /dev/null)" =~ github\.com[:/]defrostediceman/actions(\.git)?$ ]]; then
        actions=$work/repo
    fi
    # & for a step's own recipes, which fetch the shared ones unless ACTIONS names a copy
    local=()
    [[ -z "$actions" ]] || local=(--local-repository "defrostediceman/actions@main=$actions" --env ACTIONS="$actions")
    # every GitHub-hosted label runs here, on this host, as act's self-hosted; the checkout action
    # copies ACT_SOURCE into each job's workspace. XDG_DATA_HOME & XDG_RUNTIME_DIR are the real
    # ones, so rootless podman finds its images & socket: what a step writes there stays.
    env -i PATH="$PATH" HOME="$work/home" USER="${USER:-$(id -un)}" LANG=C.UTF-8 TMPDIR="${TMPDIR:-/tmp}" \
        XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}" XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" \
        "$act" "$event" -W "$workflow" -e "$work/event.json" "${select[@]}" \
        -P ubuntu-24.04=-self-hosted -P ubuntu-24.04-arm=-self-hosted -P ubuntu-latest=-self-hosted \
        --concurrent-jobs 1 --strict --no-cache-server --container-daemon-socket - \
        --artifact-server-path "$work/artifacts" --artifact-server-port "$port" --env ACT_SOURCE="$work/repo" "${local[@]}" \
        --env-file /dev/null --var-file /dev/null --secret-file /dev/null < /dev/null
