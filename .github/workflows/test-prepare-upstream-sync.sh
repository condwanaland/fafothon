#!/usr/bin/env bash

set -Eeuo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
sync_script="$script_dir/prepare-upstream-sync.sh"
test_root=$(mktemp -d "${TMPDIR:-/tmp}/fafothon-sync-test.XXXXXX")
trap 'rm -rf "$test_root"' EXIT

create_repo() {
    local repo=$1

    git init --quiet --initial-branch=main "$repo"
    git -C "$repo" config user.name "FAFOthon test"
    git -C "$repo" config user.email "fafothon-test@example.invalid"
    mkdir -p "$repo/.github/workflows" "$repo/Grammar" "$repo/Lib" "$repo/Parser"
    printf 'base lockfile\n' > "$repo/.github/workflows/actions.lock"
    printf 'name: Base\n' > "$repo/.github/workflows/ci.yml"
    printf 'base grammar\n' > "$repo/Grammar/python.gram"
    printf 'base keywords\n' > "$repo/Lib/keyword.py"
    printf 'base parser\n' > "$repo/Parser/parser.c"
    printf 'base invalid parser\n' > "$repo/Parser/parser_invalid.c"
    git -C "$repo" add .
    git -C "$repo" commit --quiet -m base
    git -C "$repo" branch upstream
}

test_generated_conflicts_are_deferred() {
    local output_file="$test_root/generated-output"
    local repo="$test_root/generated"

    create_repo "$repo"
    git -C "$repo" switch --quiet --create fork
    printf 'fork lockfile\n' > "$repo/.github/workflows/actions.lock"
    printf 'name: Fork\n' > "$repo/.github/workflows/ci.yml"
    printf 'fork grammar\n' > "$repo/Grammar/python.gram"
    printf 'fork parser\n' > "$repo/Parser/parser.c"
    git -C "$repo" add .
    git -C "$repo" commit --quiet -m 'change grammar'
    printf 'fork invalid parser\n' > "$repo/Parser/parser_invalid.c"
    git -C "$repo" add .
    git -C "$repo" commit --quiet -m 'regenerate parser'

    git -C "$repo" switch --quiet upstream
    printf 'upstream lockfile\n' > "$repo/.github/workflows/actions.lock"
    printf 'upstream parser\n' > "$repo/Parser/parser.c"
    printf 'upstream invalid parser\n' > "$repo/Parser/parser_invalid.c"
    git -C "$repo" add .
    git -C "$repo" commit --quiet -m 'update parser generator output'
    git -C "$repo" switch --quiet fork

    (
        cd "$repo"
        FAFOTHON_FORK_REF=refs/heads/fork \
        FAFOTHON_OUTPUT="$output_file" \
        FAFOTHON_UPSTREAM_BRANCH=upstream \
        FAFOTHON_UPSTREAM_REF=refs/remotes/test-upstream/main \
        FAFOTHON_UPSTREAM_URL="$repo" \
        FAFOTHON_WORK_BRANCH=sync-result \
            "$sync_script"
    )

    grep -qx 'update_needed=true' "$output_file"
    [[ $(git -C "$repo" show sync-result:.github/workflows/actions.lock) == 'upstream lockfile' ]]
    [[ $(git -C "$repo" show sync-result:.github/workflows/ci.yml) == 'name: Fork' ]]
    [[ $(git -C "$repo" show sync-result:Grammar/python.gram) == 'fork grammar' ]]
    [[ $(git -C "$repo" show sync-result:Parser/parser.c) == 'upstream parser' ]]
    [[ $(git -C "$repo" show sync-result:Parser/parser_invalid.c) == 'upstream invalid parser' ]]
}

test_source_conflicts_still_fail() {
    local source_file=$1
    local generated_file=$2
    local output_file="$test_root/source-${source_file##*/}-output"
    local repo="$test_root/source-${source_file##*/}"

    create_repo "$repo"
    git -C "$repo" switch --quiet --create fork
    printf 'fork source\n' > "$repo/$source_file"
    printf 'fork generated output\n' > "$repo/$generated_file"
    git -C "$repo" add .
    git -C "$repo" commit --quiet -m 'change source and generated output'

    git -C "$repo" switch --quiet upstream
    printf 'upstream source\n' > "$repo/$source_file"
    printf 'upstream generated output\n' > "$repo/$generated_file"
    git -C "$repo" add .
    git -C "$repo" commit --quiet -m 'update source and generated output'
    git -C "$repo" switch --quiet fork

    if (
        cd "$repo"
        FAFOTHON_FORK_REF=refs/heads/fork \
        FAFOTHON_OUTPUT="$output_file" \
        FAFOTHON_UPSTREAM_BRANCH=upstream \
        FAFOTHON_UPSTREAM_REF=refs/remotes/test-upstream/main \
        FAFOTHON_UPSTREAM_URL="$repo" \
        FAFOTHON_WORK_BRANCH=sync-result \
            "$sync_script"
    ); then
        printf 'Expected a source conflict to stop the sync.\n' >&2
        return 1
    fi

    git -C "$repo" diff --name-only --diff-filter=U | grep -Fxq "$source_file"
    git -C "$repo" diff --name-only --diff-filter=U | grep -Fxq "$generated_file"
}

test_generated_conflicts_are_deferred
test_source_conflicts_still_fail Grammar/python.gram Parser/parser.c
test_source_conflicts_still_fail .github/workflows/ci.yml .github/workflows/actions.lock
printf 'prepare-upstream-sync tests passed\n'
