#!/usr/bin/env bash

set -Eeuo pipefail

UPSTREAM_URL=${FAFOTHON_UPSTREAM_URL:-https://github.com/python/cpython.git}
UPSTREAM_BRANCH=${FAFOTHON_UPSTREAM_BRANCH:-main}
UPSTREAM_REF=${FAFOTHON_UPSTREAM_REF:-refs/remotes/fafothon-upstream/main}
FORK_REF=${FAFOTHON_FORK_REF:-refs/remotes/origin/main}
WORK_BRANCH=${FAFOTHON_WORK_BRANCH:-sync-upstream-result}
OUTPUT_FILE=${FAFOTHON_OUTPUT:-${GITHUB_OUTPUT:-}}
GENERATED_FILES=(
    .github/workflows/actions.lock
    Lib/keyword.py
    Parser/parser.c
    Parser/parser_invalid.c
)

summary() {
    if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
        printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"
    fi
}

fail() {
    printf 'error: %s\n' "$*" >&2
    summary "### Upstream synchronisation failed"
    summary ""
    summary "$*"
    exit 1
}

output() {
    if [[ -n $OUTPUT_FILE ]]; then
        printf '%s=%s\n' "$1" "$2" >> "$OUTPUT_FILE"
    fi
}

is_generated_file() {
    local candidate=$1
    local generated_file

    for generated_file in "${GENERATED_FILES[@]}"; do
        if [[ $candidate == "$generated_file" ]]; then
            return 0
        fi
    done
    return 1
}

resolve_readme_replacement_conflict() {
    local -a patch_changes unmerged_paths
    local line

    git rev-parse --verify --quiet REBASE_HEAD >/dev/null || return 1
    while IFS= read -r line; do
        unmerged_paths+=("$line")
    done < <(git diff --name-only --diff-filter=U)
    [[ ${#unmerged_paths[@]} == 1 ]] || return 1
    [[ ${unmerged_paths[0]} == README.rst ]] || return 1
    [[ $(git status --porcelain=v1 -- README.rst) == "UD README.rst" ]] ||
        return 1

    while IFS= read -r line; do
        patch_changes+=("$line")
    done < <(git diff-tree --no-commit-id --name-status -r REBASE_HEAD)
    [[ ${#patch_changes[@]} == 2 ]] || return 1
    [[ ${patch_changes[0]} == $'A\tREADME.md' ]] || return 1
    [[ ${patch_changes[1]} == $'D\tREADME.rst' ]] || return 1

    printf 'Resolving the expected README replacement conflict.\n'
    git rm --quiet -- README.rst
}

resolve_generated_file_conflicts() {
    local -a unmerged_paths
    local line

    git rev-parse --verify --quiet REBASE_HEAD >/dev/null || return 1
    while IFS= read -r line; do
        unmerged_paths+=("$line")
    done < <(git diff --name-only --diff-filter=U)
    [[ ${#unmerged_paths[@]} -gt 0 ]] || return 1

    for line in "${unmerged_paths[@]}"; do
        is_generated_file "$line" || return 1
    done

    # The workflow regenerates and validates these files after the rebase.
    printf 'Keeping upstream versions of generated files during rebase:\n'
    printf '  %s\n' "${unmerged_paths[@]}"
    git checkout --ours -- "${unmerged_paths[@]}"
    git add -- "${unmerged_paths[@]}"
}

continue_after_expected_conflicts() {
    while git rev-parse --verify --quiet REBASE_HEAD >/dev/null; do
        if resolve_generated_file_conflicts; then
            :
        elif resolve_readme_replacement_conflict; then
            :
        else
            return 1
        fi

        # Preserve the patch-stack shape when a commit only updated generated files.
        if git diff --cached --quiet; then
            git -c commit.gpgsign=false commit --allow-empty -C REBASE_HEAD
        fi

        if GIT_EDITOR=: git rebase --continue; then
            return 0
        fi
    done

    return 1
}

repo_root=$(git rev-parse --show-toplevel 2>/dev/null) ||
    fail "Run this script from a Git worktree."
cd "$repo_root"

if [[ -n $(git status --porcelain=v1 --untracked-files=all) ]]; then
    fail "The worktree must be clean before synchronisation."
fi

git show-ref --verify --quiet "$FORK_REF" ||
    fail "Fork ref $FORK_REF does not exist."

git check-ref-format "refs/heads/$WORK_BRANCH" >/dev/null ||
    fail "Invalid work branch name: $WORK_BRANCH"

if git show-ref --verify --quiet "refs/heads/$WORK_BRANCH"; then
    fail "Work branch $WORK_BRANCH already exists."
fi

printf 'Fetching CPython %s from %s\n' "$UPSTREAM_BRANCH" "$UPSTREAM_URL"
git fetch --no-tags "$UPSTREAM_URL" \
    "+refs/heads/$UPSTREAM_BRANCH:$UPSTREAM_REF"

original_sha=$(git rev-parse "$FORK_REF^{commit}")
upstream_sha=$(git rev-parse "$UPSTREAM_REF^{commit}")

output original_sha "$original_sha"
output upstream_sha "$upstream_sha"

if git merge-base --is-ancestor "$upstream_sha" "$original_sha"; then
    printf 'FAFOthon already contains CPython %s; nothing to do.\n' "$upstream_sha"
    output update_needed false
    summary "### Upstream synchronisation"
    summary ""
    summary "No update was needed. FAFOthon already contains CPython \`$upstream_sha\`."
    exit 0
fi

base_sha=$(git merge-base "$original_sha" "$upstream_sha") ||
    fail "Could not find a common ancestor for FAFOthon and CPython main."
fork_commit_count=$(git rev-list --count "$base_sha..$original_sha")

if [[ -n $(git rev-list --merges "$base_sha..$original_sha") ]]; then
    fail "The FAFOthon-specific range contains merge commits; refusing to flatten them."
fi

output base_sha "$base_sha"
output fork_commit_count "$fork_commit_count"

git switch --create "$WORK_BRANCH" "$original_sha"

if ! GIT_SEQUENCE_EDITOR=: git rebase \
    --reapply-cherry-picks \
    --empty=keep \
    --onto "$upstream_sha" \
    "$base_sha"
then
    if continue_after_expected_conflicts; then
        printf 'Rebase continued after resolving expected conflicts.\n'
    else
        {
            printf '\nRebase status:\n'
            git status --short
            printf '\nUnmerged paths:\n'
            git diff --name-only --diff-filter=U
        } >&2
        summary "### Upstream rebase conflict"
        summary ""
        summary "The rebase stopped without publishing anything. Resolve it locally and update the FAFOthon patchset separately."
        exit 1
    fi
fi

git merge-base --is-ancestor "$upstream_sha" HEAD ||
    fail "The rebased result does not contain the fetched CPython commit."

rebased_commit_count=$(git rev-list --count "$upstream_sha..HEAD")
if [[ $rebased_commit_count != "$fork_commit_count" ]]; then
    fail "Expected $fork_commit_count FAFOthon commits after rebase; found $rebased_commit_count."
fi

if [[ -n $(git rev-list --merges "$upstream_sha..HEAD") ]]; then
    fail "The rebased FAFOthon range unexpectedly contains a merge commit."
fi

if [[ -n $(git status --porcelain=v1 --untracked-files=all) ]]; then
    fail "The rebase completed with a dirty worktree."
fi

result_sha=$(git rev-parse HEAD)
output result_sha "$result_sha"
output update_needed true

printf '\nRebased %s FAFOthon commit(s) onto CPython %s.\n' \
    "$fork_commit_count" "$upstream_sha"
git log --oneline --reverse "$upstream_sha..HEAD"
printf '\nPatch comparison before and after rebase:\n'
git range-diff "$base_sha..$original_sha" "$upstream_sha..HEAD"

summary "### Upstream rebase prepared"
summary ""
summary "Rebased $fork_commit_count FAFOthon commit(s) from \`$original_sha\` onto CPython \`$upstream_sha\`."
