#!/usr/bin/env bash

set -euo pipefail

# Run `tests/scan_shipped_secrets/test_on_agent.sh` as a non-root Mac or Android agent user with Ruby,
# RubyGems, Python 3 and Info-ZIP's zip and unzip. Check the wrapper's self-install from a scratch directory,
# then run the scanner specs with the agent's real filesystem permissions and archive tools.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

if [[ "$EUID" -eq 0 ]]; then
	echo "Run as a non-root user so the read-only archive cleanup test exercises directory permissions." >&2
	exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

printf '%s' 'synthetic scanner fixture' > "$work/seed"
TOKEN="$("$REPO_ROOT/bin/hash_file" "$work/seed" | cut -c 1-40 | tr '0-9a-f' 'g-v')"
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

echo "--- :rspec: Run scanner specs as the agent user"
export GEM_HOME="$work/gems"
export PATH="$work/bin:$GEM_HOME/bin:$PATH"
"$REPO_ROOT/bin/install_trufflehog_binary" --install-dir "$work/bin"
gem install --no-document --version 3.13.0 rspec
# Match the public wrapper's Ruby encoding even when the agent starts in a C locale.
TRUFFLEHOG_REQUIRED=1 ruby -EUTF-8 -S rspec "$REPO_ROOT/tests/test_scan_shipped_secrets.rb"
