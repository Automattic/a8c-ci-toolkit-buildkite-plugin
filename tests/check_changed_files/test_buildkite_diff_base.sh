#!/usr/bin/env bash

set -euo pipefail

# Run `tests/check_changed_files/test_buildkite_diff_base.sh` without arguments.
# Uses real Git history and jq, with a stub for Buildkite webhook metadata.
# Exits non-zero on the first failure.

source "$(dirname "${BASH_SOURCE[0]}")/../pr_changed_files/test_helpers.sh"

repo_path=$(create_tmp_repo_dir)
trap 'cd "$REPO_ROOT"; cleanup_git_repo "$repo_path"' EXIT
init_test_repo "$repo_path"
base=$(git rev-parse HEAD)
echo code > app.swift
git add app.swift
git commit -m 'Update the app'
code=$(git rev-parse HEAD)
echo docs > README.md
git add README.md
git commit -m 'Update the README'
head=$(git rev-parse HEAD)

mkdir "$repo_path/bin"
cat > "$repo_path/bin/buildkite-agent" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == "meta-data get buildkite:webhook" ]] || exit 1
printf '%s\n' "$WEBHOOK"
exit "${AGENT_EXIT:-0}"
STUB
chmod +x "$repo_path/bin/buildkite-agent"
export PATH="$repo_path/bin:$PATH"
export BUILDKITE_BRANCH=main BUILDKITE_PIPELINE_DEFAULT_BRANCH=main BUILDKITE_SOURCE=webhook
export BUILDKITE_PULL_REQUEST=false BUILDKITE_PULL_REQUEST_BASE_BRANCH=base
unset BUILDKITE_TAG CI_CHANGED_FILES_BASE CI_FULL_BUILD AGENT_EXIT

WEBHOOK=$(jq -nc --arg before "$base" --arg after "$head" \
    '{ref:"refs/heads/main", forced:false, before:$before, after:$after}')
export WEBHOOK

# For every fallback the caller needs both a non-zero exit and no SHA.
expect_no_base() {
    local reason="$1" output
    shift
    if output=$(env "$@" buildkite_diff_base 2>"$repo_path/error"); then
        echo "Expected no diff base for $reason, got '$output'" >&2
        exit 1
    fi
    assert_equal "$output" '' "$reason"
}

# Build the invalid fixtures separately so a typo in a jq filter fails the test.
reject_webhook() {
    local event
    event=$(jq -ce "$2" <<< "$WEBHOOK")
    expect_no_base "$1" WEBHOOK="$event"
}

echo '--- Webhook pushes'
assert_command_result 1 '' 'No arguments accepted' buildkite_diff_base unexpected
push_base=$(buildkite_diff_base)
assert_equal "$push_base" "$base" 'Use the previous push tip'
assert_command_result 1 '' 'A final README commit cannot hide code' check_changed_files --base "$push_base" --all-match '*.md'

docs_push=$(jq --arg sha "$code" '.before = $sha' <<< "$WEBHOOK")
docs_base=$(WEBHOOK="$docs_push" buildkite_diff_base)
assert_command_result 0 '' 'README alone in a separate push' check_changed_files --base "$docs_base" --all-match '*.md'

expect_no_base 'Missing metadata' WEBHOOK=''
expect_no_base 'Metadata command failed after printing data' AGENT_EXIT=1
expect_no_base 'Full push build' CI_FULL_BUILD=1
assert_command_result 0 "$base" 'An override cannot shorten a push' env CI_CHANGED_FILES_BASE=HEAD^ buildkite_diff_base
assert_command_result 0 "$base" 'Only the verified range matters' env WEBHOOK="$(jq 'del(.forced)' <<< "$WEBHOOK")" buildkite_diff_base
expect_no_base 'Multiple payloads' WEBHOOK="$WEBHOOK$WEBHOOK"
reject_webhook 'Wrong branch' '.ref = "refs/heads/other"'
reject_webhook 'Checkout moved' '.after = .before'
reject_webhook 'Invalid tip' '.before = "HEAD^"'
reject_webhook 'No previous tip' '.before = "0"*40'
assert_equal "$(cat "$repo_path/error")" '' 'A new branch needs no Git lookup for the zero SHA'
expect_no_base 'Cannot override webhook' WEBHOOK='' CI_CHANGED_FILES_BASE=base

echo '--- PRs and recovery builds'
# A release backmerge may need to compare a version file with the PR target itself.
target=$(git commit-tree "$base^{tree}" -p "$base" -m 'Advance the PR target')
git push origin "$target:refs/heads/base"
assert_command_result 0 "$base" 'PR merge base' env BUILDKITE_BRANCH=feature BUILDKITE_PULL_REQUEST=123 buildkite_diff_base
assert_equal "$(git rev-parse FETCH_HEAD)" "$target" 'FETCH_HEAD holds the latest PR target'
expect_no_base 'Unknown PR target' BUILDKITE_PULL_REQUEST=123 BUILDKITE_PULL_REQUEST_BASE_BRANCH=missing
expect_no_base 'Tag' BUILDKITE_TAG=v1
expect_no_base 'Non-default branch' BUILDKITE_PIPELINE_DEFAULT_BRANCH=develop
expect_no_base 'Missing PR context' BUILDKITE_PULL_REQUEST=''
expect_no_base 'Full PR build' BUILDKITE_PULL_REQUEST=123 CI_FULL_BUILD=1
expect_no_base 'Scheduled build' BUILDKITE_SOURCE=schedule CI_CHANGED_FILES_BASE=base
expect_no_base 'Triggered PR' BUILDKITE_SOURCE=trigger_job BUILDKITE_PULL_REQUEST=123 CI_CHANGED_FILES_BASE=base
for source in ui api trigger_job; do
    expect_no_base "No recovery base for $source" BUILDKITE_SOURCE="$source"
    expect_no_base "Full build takes priority for $source" BUILDKITE_SOURCE="$source" CI_FULL_BUILD=1 CI_CHANGED_FILES_BASE=HEAD^
    expect_no_base "Recovery outside the default branch for $source" BUILDKITE_SOURCE="$source" BUILDKITE_BRANCH=release CI_CHANGED_FILES_BASE=HEAD^
    assert_command_result 0 "$code" "Explicit base for $source" env BUILDKITE_SOURCE="$source" CI_CHANGED_FILES_BASE=HEAD^ buildkite_diff_base
done

unrelated=$(git commit-tree 'HEAD^{tree}' -p base -m 'Divergent branch')
reject_webhook 'Rewritten history' ".forced = true | .before = \"$unrelated\""
reject_webhook 'Unavailable commit' '.before = "e"*40'
export BUILDKITE_SOURCE=api
expect_no_base 'Divergent commit' CI_CHANGED_FILES_BASE="$unrelated"
expect_no_base 'Identical tip' CI_CHANGED_FILES_BASE=HEAD
expect_no_base 'Missing history' CI_CHANGED_FILES_BASE=missing

git commit --allow-empty -m '[skip ci] Bump build number'
previous=$(git rev-parse HEAD)
git commit --allow-empty -m 'Next push'
WEBHOOK=$(jq --arg before "$previous" --arg after "$(git rev-parse HEAD)" '.before = $before | .after = $after' <<< "$WEBHOOK")
assert_command_result 0 "$previous" 'A previous skip marker does not change the push range' \
    env BUILDKITE_SOURCE=webhook buildkite_diff_base
