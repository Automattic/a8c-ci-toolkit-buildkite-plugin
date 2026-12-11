#!/usr/bin/env bash

set -euo pipefail

# Runs `scan_shipped_secrets` the way a pipeline does, letting it install its own TruffleHog,
# on a fake `.app` holding a fake Zendesk-shaped token. Runs from a scratch directory so rbenv
# resolves Ruby as it would in a calling repo, not from this plugin's `.ruby-version`.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

printf '%s' 'synthetic scanner fixture' > "$work/seed"
TOKEN="$("$REPO_ROOT/bin/hash_file" "$work/seed" | cut -c 1-40)"
mkdir -p "$work/demo.app"
printf '\317\372\355\376\014\000\000\001zendesk\000%s\000' "$TOKEN" > "$work/demo.app/demo"
printf '%s' "$TOKEN" > "$work/token"
digest="$("$REPO_ROOT/bin/hash_file" "$work/token" | cut -c 1-16)"
expected="UNAPPROVED  ZendeskShapedToken  $digest  demo.app/demo"
echo '[]' > "$work/baseline.yml"

cd "$work"
status=0
output="$("$REPO_ROOT/bin/scan_shipped_secrets" --baseline baseline.yml demo.app 2>&1)" || status=$?
echo "$output"

echo "--- :mag: Verify the scan failed on the token, without printing it"
if [[ "$status" -ne 1 ]]; then
	echo "Expected exit status 1, got $status" >&2
	exit 1
fi
if [[ "$output" != *"$expected"* ]]; then
	echo "Expected the output to include: $expected" >&2
	exit 1
fi
if [[ "$output" == *"$TOKEN"* ]]; then
	echo "The output includes the token's value" >&2
	exit 1
fi

echo "OK: scan_shipped_secrets installed TruffleHog and reported the token by digest"
