#!/usr/bin/env bash

set -euo pipefail

# Run `tests/scan_shipped_secrets/test_on_agent.sh` on a Mac agent with Ruby and Python 3 (plistlib).
# From a scratch directory, the wrapper uses the caller's Ruby and installs its own TruffleHog.
# The test succeeds when the scan reports the synthetic token by digest in both a Mach-O and a binary plist.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

printf '%s' 'synthetic scanner fixture' > "$work/seed"
TOKEN="$("$REPO_ROOT/bin/hash_file" "$work/seed" | cut -c 1-40)"
mkdir -p "$work/demo.app"
printf '\317\372\355\376\014\000\000\001zendesk\000%s\000' "$TOKEN" > "$work/demo.app/demo"
printf '%s' "$TOKEN" > "$work/token"
python3 -I "$REPO_ROOT/tests/scan_shipped_secrets/plist_fixture.py" shared "$work/demo.app/Settings.plist" < "$work/token"
digest="$("$REPO_ROOT/bin/hash_file" "$work/token" | cut -c 1-16)"
echo '[]' > "$work/baseline.yml"

cd "$work"
status=0
output="$("$REPO_ROOT/bin/scan_shipped_secrets" --baseline baseline.yml demo.app 2>&1)" || status=$?
if [[ "$output" == *"$TOKEN"* ]]; then
	echo "The output includes the token's value" >&2
	exit 1
fi
echo "$output"

echo "--- :mag: Verify the scan failed on the token, without printing it"
if [[ "$status" -ne 1 ]]; then
	echo "Expected exit status 1, got $status" >&2
	exit 1
fi
for source in demo.app/demo demo.app/Settings.plist; do
	expected="  UNAPPROVED  ZendeskShapedToken  $digest  $source"
	if ! grep -Fxq "$expected" <<< "$output"; then
		echo "Missing finding for $source" >&2
		exit 1
	fi
done

echo "OK: scan_shipped_secrets installed TruffleHog and reported both files by digest"
