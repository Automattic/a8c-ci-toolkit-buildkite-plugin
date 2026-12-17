#!/usr/bin/env bash

set -euo pipefail

# Run `tests/check_changed_files/test_buildkite_diff_base.sh` without arguments.
# Uses real Git history and jq, with local stand-ins for Buildkite and GitHub.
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
cat > "$repo_path/bin/curl" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *" --header @- "* ]] || exit 1
printf '%s\n' "$@" > request
cat > headers
printf '%s\n' "$STATUS"
exit "${CURL_EXIT:-0}"
STUB
chmod +x "$repo_path/bin/"*
export PATH="$repo_path/bin:$PATH"
export BUILDKITE_BRANCH=main BUILDKITE_PIPELINE_DEFAULT_BRANCH=main BUILDKITE_SOURCE=webhook
export BUILDKITE_PULL_REQUEST=false BUILDKITE_PULL_REQUEST_BASE_BRANCH=base
export BUILDKITE_ORGANIZATION_SLUG=example BUILDKITE_PIPELINE_SLUG=app
unset BUILDKITE_TAG CI_CHANGED_FILES_BASE GITHUB_TOKEN AGENT_EXIT CURL_EXIT

command_args=(buildkite_diff_base org/repo buildkite/app/main-push)
WEBHOOK=$(jq -nc --arg before "$base" --arg after "$head" \
    '{ref:"refs/heads/main", forced:false, before:$before, after:$after}')
STATUS=$(jq -nc --arg sha "$base" '{sha:$sha, statuses:[
    {context:"buildkite/app", state:"success", target_url:"https://buildkite.com/example/app/builds/11"},
    {context:"buildkite/app/main-push", state:"success", target_url:"https://buildkite.com/example/app/builds/10"}
]}')
export WEBHOOK STATUS

# For every fallback the caller needs both a non-zero exit and no SHA.
expect_no_base() {
    local reason="$1" output
    shift
    if output=$(env "$@" "${command_args[@]}" 2>"$repo_path/error"); then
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

reject_status() {
    local response
    response=$(jq -ce "$2" <<< "$STATUS")
    expect_no_base "$1" STATUS="$response"
}

echo '--- Webhook pushes'
assert_command_result 1 '' 'Missing status context' buildkite_diff_base org/repo
assert_command_result 1 '' 'Invalid repository' buildkite_diff_base org/repo/extra context
push_base=$("${command_args[@]}")
assert_equal "$push_base" "$base" 'Use the previous push tip'
assert_command_result 1 '' 'A final README commit cannot hide code' check_changed_files --base "$push_base" --all-match '*.md'
assert_command_result 0 '' 'Request statuses for the previous tip' \
    grep -Fxq "https://api.github.com/repos/org/repo/commits/$base/status?per_page=100" request
assert_equal "$(cat headers)" '' 'Public repo without a token'

assert_command_result 0 "$base" 'Authenticated lookup' env GITHUB_TOKEN=test-token "${command_args[@]}"
assert_equal "$(cat headers)" 'Authorization: Bearer test-token' 'Token goes to curl on stdin'
assert_command_result 1 '' 'Token stays out of curl arguments' grep -q test-token request

# The same README can skip the build when the earlier code already passed.
docs_push=$(jq --arg sha "$code" '.before = $sha' <<< "$WEBHOOK")
code_status=$(jq --arg sha "$code" '.sha = $sha' <<< "$STATUS")
docs_base=$(WEBHOOK="$docs_push" STATUS="$code_status" "${command_args[@]}")
assert_command_result 0 '' 'README alone after a green build' check_changed_files --base "$docs_base" --all-match '*.md'
WEBHOOK="$docs_push" STATUS="$code_status" reject_status 'README after a canceled build' '.statuses[1].state = "error"'

: > request
expect_no_base 'Missing metadata' WEBHOOK=''
expect_no_base 'Metadata command failed after printing data' AGENT_EXIT=1
reject_webhook 'Force push' '.forced = true'
reject_webhook 'Missing forced flag' 'del(.forced)'
reject_webhook 'Wrong branch' '.ref = "refs/heads/other"'
reject_webhook 'Checkout moved' '.after = .before'
reject_webhook 'Invalid tip' '.before = "HEAD^"'
reject_webhook 'No previous tip' '.before = "0"*40'
assert_equal "$(cat "$repo_path/error")" '' 'A new branch needs no Git lookup for the zero SHA'
expect_no_base 'Cannot override webhook' WEBHOOK='' CI_CHANGED_FILES_BASE=base
assert_equal "$(cat request)" '' 'Invalid webhooks never reach GitHub'

expect_no_base 'HTTP failure even with a response' CURL_EXIT=22
expect_no_base 'Malformed status' STATUS='not JSON'
expect_no_base 'Wrong SHA' STATUS="$code_status"
reject_status 'Only a scheduled build passed' 'del(.statuses[1])'
reject_status 'Ambiguous status' '.statuses += [.statuses[1]]'
reject_status 'Missing pipeline URL' 'del(.statuses[1].target_url)'
reject_status 'Different pipeline' '.statuses[1].target_url = "https://buildkite.com/example/other/builds/10"'
reject_status 'Prior push is pending' '.statuses[1].state = "pending"'
reject_status 'Prior push failed' '.statuses[1].state = "failure"'

echo '--- PRs and recovery builds do not need a GitHub status'
: > request
assert_command_result 0 "$base" 'PR merge base' env BUILDKITE_BRANCH=feature BUILDKITE_PULL_REQUEST=123 "${command_args[@]}"
expect_no_base 'Unknown PR target' BUILDKITE_PULL_REQUEST=123 BUILDKITE_PULL_REQUEST_BASE_BRANCH=missing
expect_no_base 'Tag' BUILDKITE_TAG=v1
expect_no_base 'Non-default branch' BUILDKITE_PIPELINE_DEFAULT_BRANCH=develop
expect_no_base 'Missing PR context' BUILDKITE_PULL_REQUEST=''
expect_no_base 'Manual build' BUILDKITE_SOURCE=ui CI_CHANGED_FILES_BASE=base
expect_no_base 'Scheduled build' BUILDKITE_SOURCE=schedule CI_CHANGED_FILES_BASE=base
expect_no_base 'Triggered PR' BUILDKITE_SOURCE=trigger_job BUILDKITE_PULL_REQUEST=123 CI_CHANGED_FILES_BASE=base
for source in api trigger_job; do
    expect_no_base "No recovery base for $source" BUILDKITE_SOURCE="$source"
    assert_command_result 0 "$code" "Explicit base for $source" env BUILDKITE_SOURCE="$source" CI_CHANGED_FILES_BASE=HEAD^ "${command_args[@]}"
done

export BUILDKITE_SOURCE=api
unrelated=$(git commit-tree 'HEAD^{tree}' -p base -m 'Divergent branch')
expect_no_base 'Divergent commit' CI_CHANGED_FILES_BASE="$unrelated"
expect_no_base 'Identical tip' CI_CHANGED_FILES_BASE=HEAD
expect_no_base 'Missing history' CI_CHANGED_FILES_BASE=missing
for marker in '[ci skip]' '[Skip CI]' '[skip-ci]' '[CI-SKIP]'; do
    git commit --allow-empty -m 'Previous push' -m "$marker"
    git commit --allow-empty -m 'Next push'
    expect_no_base "Previous commit has $marker" CI_CHANGED_FILES_BASE=HEAD^
done
assert_command_result 0 "$(git rev-parse HEAD~2)" 'An older skip marker does not disqualify a later tip' \
    env CI_CHANGED_FILES_BASE=HEAD~2 "${command_args[@]}"
assert_equal "$(cat request)" '' 'No status request for PRs, recovery or ineligible builds'
