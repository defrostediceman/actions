# Checks out GITHUB_REPOSITORY at INPUT_REF in the workspace with git alone, for the checkout action: INPUT_FETCH_DEPTH
# commits (0 for all history, branches & tags), fetched with INPUT_TOKEN, kept in the local git config only with
# INPUT_PERSIST_CREDENTIALS true. Each comes in the environment, so the token never reaches the command line. Under
# act (just act), copies the clone just act made. Linux runners only.
[group('checkout')]
checkout:
    #!/usr/bin/env bash
    set -euo pipefail
    # Under act, the code under test, which may not be on GitHub, is the clone just act made.
    if [[ "${ACT:-}" == true ]]; then
        [[ -d "${ACT_SOURCE:-}/.git" ]] || {
            echo "::error::under act, run through just act, which sets ACT_SOURCE"; exit 1
        }
        # once per job: a later checkout step finds it there
        if [[ ! -e "$GITHUB_WORKSPACE/.git" ]]; then
            cp -a "$ACT_SOURCE/." "$GITHUB_WORKSPACE/"
        fi
        git -C "$GITHUB_WORKSPACE" log -1 --format='under act: %H with tracked edits'
        exit 0
    fi
    # Only GitHub takes the mask below out of the output: anywhere else it would print the token.
    [[ "${GITHUB_ACTIONS:-}" == true ]] || {
        echo "checkout runs in GitHub Actions only" >&2; exit 1
    }

    [[ "$INPUT_FETCH_DEPTH" =~ ^(0|[1-9][0-9]*)$ ]] || {
        echo "::error::fetch-depth must be a number"; exit 1
    }
    [[ "$INPUT_REF" != -* && "$INPUT_REF" != *:* ]] || {
        echo "::error::ref must be a commit or ref name"; exit 1
    }

    basic=$(printf 'x-access-token:%s' "$INPUT_TOKEN" | base64 | tr -d '\n')
    echo "::add-mask::$basic"
    key="http.$GITHUB_SERVER_URL/.extraheader"

    # The header goes in the environment, not argv, and reaches disk only when kept.
    export GIT_CONFIG_COUNT=2
    export GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$GITHUB_WORKSPACE"
    export GIT_CONFIG_KEY_1="$key" GIT_CONFIG_VALUE_1="AUTHORIZATION: basic $basic"

    cd "$GITHUB_WORKSPACE"
    git init -q .
    git config --local --unset-all "$key" || true
    git remote remove origin 2> /dev/null || true
    git remote add origin "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY"

    if [[ "$INPUT_FETCH_DEPTH" == 0 ]]; then
        shallow=()
        [[ "$(git rev-parse --is-shallow-repository)" == false ]] || shallow=(--unshallow)
        # the tags by name too: --prune leaves those of --tags that were deleted on GitHub
        git fetch -q --prune "${shallow[@]}" -- origin '+refs/heads/*:refs/remotes/origin/*' '+refs/tags/*:refs/tags/*'
        git fetch -q -- origin "$INPUT_REF"
    else
        git fetch -q --no-tags --depth="$INPUT_FETCH_DEPTH" -- origin "$INPUT_REF"
    fi
    git checkout -q --force --detach FETCH_HEAD
    git clean -ffdxq

    if [[ "$INPUT_PERSIST_CREDENTIALS" == true ]]; then
        printf '[http "%s/"]\n\textraheader = AUTHORIZATION: basic %s\n' "$GITHUB_SERVER_URL" "$basic" >> .git/config
    fi
    git log -1 --format='checked out %H'
