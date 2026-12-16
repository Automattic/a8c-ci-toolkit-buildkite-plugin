#!/usr/bin/env bats

# `notify_skipped_steps` and `buildkite-agent` are stubbed: the tests pin what each receives (arguments, STDIN and environment).
# `notify_skipped_steps` has its own tests, and the plugin-tester image has neither Python nor `git` to run the real one.

SCRIPT="$BATS_TEST_DIRNAME/../bin/buildkite-pipeline-upload"

setup() {
	unset GIT_CONFIG_COUNT FROM_VARS

	TEST_DIR="$(mktemp -d)"
	export TEST_DIR
	mkdir -p "$TEST_DIR/bin" "$TEST_DIR/repo/.buildkite"

	cat > "$TEST_DIR/bin/notify_skipped_steps" <<-'STUB'
		#!/usr/bin/env bash
		env > "$TEST_DIR/notify.env"
		printf '[%s]' "$@" > "$TEST_DIR/notify.args"
		[[ -z "${NOTIFY_FAILS:-}" ]] || exit 1
		cat
	STUB
	cat > "$TEST_DIR/bin/buildkite-agent" <<-'STUB'
		#!/usr/bin/env bash
		env > "$TEST_DIR/agent.env"
		printf '[%s]' "$@" > "$TEST_DIR/agent.args"
		cat > "$TEST_DIR/agent.stdin"
		exit "${AGENT_STATUS:-0}"
	STUB
	chmod +x "$TEST_DIR/bin/"*
	PATH="$TEST_DIR/bin:$PATH"

	cd "$TEST_DIR/repo"
	echo "steps: [from-file]" > .buildkite/pipeline.yml
}

teardown() {
	rm -rf "$TEST_DIR"
}

assert_uploaded() {
	[ "$(cat "$TEST_DIR/agent.stdin")" = "$1" ]
}

# `notify_skipped_steps` and the upload must get the same options and variables, or they could disagree on the steps to skip
assert_options() {
	[ "$(cat "$TEST_DIR/notify.args")" = "$1" ]
	[ "$(cat "$TEST_DIR/agent.args")" = "[pipeline][upload]$1" ]
}

assert_env() {
	grep -qxF -- "$1" "$TEST_DIR/notify.env"
	grep -qxF -- "$1" "$TEST_DIR/agent.env"
}

@test "--help prints usage without uploading" {
	run "$SCRIPT" --help
	[ "$status" -eq 0 ]
	[[ "$output" =~ "usage: buildkite-pipeline-upload" ]]
	[ ! -e "$TEST_DIR/agent.args" ]
}

@test "uploads the given file" {
	run "$SCRIPT" .buildkite/pipeline.yml
	[ "$status" -eq 0 ]
	assert_uploaded "steps: [from-file]"
	assert_options "[--fetch-diff-base]"
}

@test "uploads STDIN without a file" {
	run bash -c 'echo "steps: [from-stdin]" | "$1"' _ "$SCRIPT"
	[ "$status" -eq 0 ]
	assert_uploaded "steps: [from-stdin]"
	assert_options "[--fetch-diff-base]"
}

@test "passes the other arguments through, with a file" {
	run "$SCRIPT" .buildkite/pipeline.yml --replace --job "some id"
	[ "$status" -eq 0 ]
	assert_uploaded "steps: [from-file]"
	assert_options "[--fetch-diff-base][--replace][--job][some id]"
}

@test "passes the other arguments through, with STDIN" {
	run bash -c 'echo "steps: [from-stdin]" | "$1" --replace' _ "$SCRIPT"
	[ "$status" -eq 0 ]
	assert_uploaded "steps: [from-stdin]"
	assert_options "[--fetch-diff-base][--replace]"
}

@test "a missing file fails without uploading" {
	run "$SCRIPT" .buildkite/nope.yml
	[ "$status" -ne 0 ]
	[[ "$output" =~ "nope.yml" ]]
	[ ! -e "$TEST_DIR/agent.args" ]
}

@test "shared-pipeline-vars is sourced before the upload" {
	echo 'export FROM_VARS=yes' > .buildkite/shared-pipeline-vars
	run "$SCRIPT" .buildkite/pipeline.yml
	[ "$status" -eq 0 ]
	assert_env "FROM_VARS=yes"
}

@test "shared-pipeline-vars can use unset variables and failing pipes" {
	printf '%s\n' 'export FROM_VARS="x$NOT_SET_ANYWHERE"' 'false | true' > .buildkite/shared-pipeline-vars
	run "$SCRIPT" .buildkite/pipeline.yml
	[ "$status" -eq 0 ]
	assert_env "FROM_VARS=x"
}

@test "shared-pipeline-vars can't consume the pipeline or the arguments" {
	printf '%s\n' 'cat > /dev/null' 'export FROM_VARS="$#"' 'set -- changed' > .buildkite/shared-pipeline-vars
	run bash -c 'echo "steps: [from-stdin]" | "$1" --replace' _ "$SCRIPT"
	[ "$status" -eq 0 ]
	assert_uploaded "steps: [from-stdin]"
	assert_options "[--fetch-diff-base][--replace]"
	assert_env "FROM_VARS=0"
}

# Only fails without the fix on Bash < 4.4, where expanding an empty array is an error under `set -u`
@test "shared-pipeline-vars can set -u, without any argument" {
	echo 'set -u' > .buildkite/shared-pipeline-vars
	run bash -c 'echo "steps: [from-stdin]" | "$1"' _ "$SCRIPT"
	[ "$status" -eq 0 ]
	assert_uploaded "steps: [from-stdin]"
	assert_options "[--fetch-diff-base]"
}

@test "a failure in shared-pipeline-vars fails without uploading" {
	echo 'false' > .buildkite/shared-pipeline-vars
	run "$SCRIPT" .buildkite/pipeline.yml
	[ "$status" -ne 0 ]
	[ ! -e "$TEST_DIR/agent.args" ]
}

@test "renames are off, for the dry run and the upload" {
	run "$SCRIPT" .buildkite/pipeline.yml
	[ "$status" -eq 0 ]
	assert_env "GIT_CONFIG_COUNT=1"
	assert_env "GIT_CONFIG_KEY_0=diff.renames"
	assert_env "GIT_CONFIG_VALUE_0=false"
}

@test "existing GIT_CONFIG_* entries are kept" {
	run env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=bot "$SCRIPT" .buildkite/pipeline.yml
	[ "$status" -eq 0 ]
	assert_env "GIT_CONFIG_COUNT=2"
	assert_env "GIT_CONFIG_KEY_0=user.name"
	assert_env "GIT_CONFIG_VALUE_0=bot"
	assert_env "GIT_CONFIG_KEY_1=diff.renames"
	assert_env "GIT_CONFIG_VALUE_1=false"
}

@test "a failure of notify_skipped_steps fails the command" {
	run env NOTIFY_FAILS=1 "$SCRIPT" .buildkite/pipeline.yml
	[ "$status" -ne 0 ]
}

@test "a failure of the upload fails the command" {
	run env AGENT_STATUS=3 "$SCRIPT" .buildkite/pipeline.yml
	[ "$status" -eq 3 ]
}
