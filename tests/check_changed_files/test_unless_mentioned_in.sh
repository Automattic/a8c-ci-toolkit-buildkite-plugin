#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../pr_changed_files/test_helpers.sh"

echo "--- :git: Testing --unless-mentioned-in"

repo_path=$(create_tmp_repo_dir)
trap 'cd "$REPO_ROOT"; cleanup_git_repo "$repo_path"' EXIT
init_test_repo "$repo_path"
unset BUILDKITE_PULL_REQUEST BUILDKITE_PULL_REQUEST_BASE_BRANCH

# `ios/` and `android/` stand in for two platforms that should skip each other's changes,
# except where one reads the other's files.
mkdir -p ios/Tests/Resources ios/Sources/Helpers android/src/test android/src/main docs 'ios/Odd (1)'
echo '{}' > ios/Tests/Resources/fixture.json
echo '{}' > ios/Tests/Resources/other.json
echo 'class Editor {}' > ios/Sources/Editor.swift
echo 'class Search {}' > ios/Sources/Helpers/Search.swift
echo 'class Strings {}' > ios/Sources/Strings.swift
echo 'data' > 'ios/Odd (1)/a+b.txt'
echo 'data' > ios/Sources/Data.json
echo 'class Fixtures { val dir = "../ios/Tests/Resources" }' > android/src/test/Fixtures.kt
echo '// Port of ios/Sources/Helpers/Search.swift' > android/src/main/Search.kt
echo '// Mirrors ios/Sources/Strings.swift.' > android/src/main/Strings.kt
echo 'Reads ios/Odd (1)/a+b.txt' > android/src/main/odd.txt
echo 'See ios/Sources/Data' > android/src/main/data.txt
echo 'Not ios/Sources/Editor.swift, though it says so' > docs/guide.md
echo 'Edit README.md' > android/src/main/readme.txt
git add .
git commit -m 'Add both platforms'

change() {
    echo change >> "$1"
    git add -A
    git commit -m "Change $1"
}

skip_android=(--stdout --all-match 'docs/*' 'ios/*' 'README.md' --unless-mentioned-in 'android/*')

change ios/Sources/Editor.swift
assert_command_result 0 true 'Unmentioned file stays skippable' check_changed_files "${skip_android[@]}"
assert_command_result 0 false 'Any file matching the patterns can mention' check_changed_files --stdout --all-match 'docs/*' 'ios/*' --unless-mentioned-in 'docs/*'

change ios/Tests/Resources/fixture.json
assert_command_result 0 false 'Mentioned directory makes its files unskippable' check_changed_files "${skip_android[@]}"
assert_command_result 0 false 'Mentioned directory reported on stderr' check_changed_files "${skip_android[@]}" 2> "$repo_path/error"
assert_equal "$(cat "$repo_path/error")" "'ios/Tests/Resources/fixture.json' or one of its directories is mentioned in 'android/src/test/Fixtures.kt'" 'Mention names the file that makes the job run'
assert_command_result 1 '' 'Mentioned file fails --all-match without --stdout' check_changed_files --all-match 'ios/*' --unless-mentioned-in 'android/*'

change ios/Sources/Strings.swift
assert_command_result 0 false 'Mention followed by a full stop counts' check_changed_files "${skip_android[@]}"

change ios/Sources/Helpers/Search.swift
assert_command_result 0 false 'Mentioned file is unskippable' check_changed_files "${skip_android[@]}"

change ios/Sources/Editor.swift
assert_command_result 0 true 'A deeper path does not mention its ancestors' check_changed_files "${skip_android[@]}"

change ios/Sources/Data.json
assert_command_result 0 true 'A shorter path does not mention a longer one' check_changed_files "${skip_android[@]}"

change 'ios/Odd (1)/a+b.txt'
assert_command_result 0 false 'Regex characters in a path match literally' check_changed_files "${skip_android[@]}"

change README.md
assert_command_result 0 true 'Single-segment paths do not count' check_changed_files "${skip_android[@]}"

git rm -q ios/Tests/Resources/other.json
git commit -m 'Delete a fixture'
assert_command_result 0 false 'Deleting a file in a mentioned directory counts' check_changed_files "${skip_android[@]}"

change android/src/main/Search.kt
assert_command_result 0 false 'Files outside --all-match still fail' check_changed_files "${skip_android[@]}"

assert_command_result 255 '' 'Requires --all-match' check_changed_files --any-match 'ios/*' --unless-mentioned-in 'android/*'
assert_command_result 255 '' 'Requires a match mode' check_changed_files --unless-mentioned-in 'android/*'
assert_command_result 255 '' 'Requires a pattern' check_changed_files --all-match 'ios/*' --unless-mentioned-in
assert_command_result 255 '' 'Requires a pattern before the next option' check_changed_files --all-match 'ios/*' --unless-mentioned-in --stdout

echo '✅ --unless-mentioned-in tests passed'
