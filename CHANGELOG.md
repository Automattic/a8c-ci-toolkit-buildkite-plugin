# Changelog

The format of this document is inspired by [Keep a Changelog](https://keepachangelog.com/en/1.0.0/) and the project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

<!-- This is a comment, you won't see it when GitHub renders the Markdown file.

When releasing a new version:

1. Update the `## Unreleased` header to `## <version_number>`
2. Remove any empty section (those with `_None._`)
3. Add a new "Unreleased" section for the next iteration, by copy/pasting the following template:

## Unreleased

### Breaking Changes

_None._

### New Features

_None._

### Bug Fixes

_None._

### Internal Changes

_None._

-->

## Unreleased

### Breaking Changes

_None._

### New Features

_None._

### Bug Fixes

_None._

### Internal Changes

_None._

## 8.5.0

### New Features

- `scan_shipped_secrets` can now check Android APKs and App Bundles against an app’s shipped-credentials baseline using the Android SDK’s `aapt2`. The scanner exits with code 2 if it cannot reliably read DEX strings or compiled resources. [#280]

### Bug Fixes

- `scan_shipped_secrets` filters false positives at TruffleHog chunk boundaries for detectors configured to match fixed-length words. [#292]

## 8.4.0

### New Features

- Add `buildkite_diff_base` to pick a comparison commit for PRs and verified default-branch pushes. `pr_changed_files --print-base` prints the PR merge base. [#290]

### Internal Changes

- Upload the helper tests through `buildkite-pipeline-upload`. [#286]

## 8.3.1

### Bug Fixes

- `buildkite-pipeline-upload` works without arguments on Bash older than 4.4 when `shared-pipeline-vars` sets `-u`. [#287]

## 8.3.0

**Upgrading from 8.2.0?** The new `scan_shipped_secrets` checks can flag builds that previously passed. Rescan a representative release against your existing baseline and review any new findings before changing approvals.

### New Features

- Add `buildkite-pipeline-upload` command. [#284]
- `notify_skipped_steps` accepts the options of `buildkite-agent pipeline upload`, for its dry run. [#284]
- A `scan_shipped_secrets` baseline entry can approve every finding of a detector in files matching a `path` glob, with optional `except` digests, instead of a single `digest`. The scanner compares digests case-insensitively and rejects unknown baseline fields. [#283]
- On macOS, `scan_shipped_secrets` accepts a `.pkg` installer containing an app and scans every component it would install. [#282]
- `scan_shipped_secrets` detects standalone hex values of 32 to 64 characters with at least eight distinct digits (ignoring case), and HTTP(S) URLs with credentials before the host, such as a Sentry DSN. [#279]

### Bug Fixes

- `scan_shipped_secrets` reports a standalone hex value near Zendesk as `BareHexKey` once. Contextual matches in longer strings keep their `ZendeskShapedToken` identity, and existing `URI` approvals still apply to the same HTTP credential. For a standalone hex value previously approved as `ZendeskShapedToken`, update the detector name and keep the digest. [#279]
- `scan_shipped_secrets` shows each input path and the directory it scans inside each archive. [#281]

### Internal Changes

- `make rubocop` checks all Ruby files without applying automatic fixes. [#278]

## 8.2.0

### New Features

- Add `scan_shipped_secrets` to check a shipped `.xcarchive.zip`, `.ipa` or `.app` against the app's reviewed credential baseline. Findings are reported by digest. Scanning binary plists requires Python 3 with its standard `plistlib` module. [#276]
- Add `install_trufflehog_binary`, which installs a version-pinned TruffleHog after verifying its SHA-256. [#276]

## 8.1.0

### Breaking Changes

- Rename `commit_changed_files` (new in 8.0.0) to `check_changed_files`, so the name doesn't suggest that it makes commits. [#272]

## 8.0.1

### Bug Fixes

- `annotate_test_failures` now runs on the calling repo's Ruby instead of the plugin's own `.ruby-version`, so it works on CI images without Ruby 3.4.9. [#269]

## 8.0.0

### Breaking Changes

- `pr_changed_files` now exits 255 when it cannot compute the PR diff or merge base. With `--stdout`, these errors previously printed `false` and now leave stdout empty. See the [8.0.0 migration guide](./MIGRATION.md#from-700-to-800) for handling errors in callers. [#243]

### New Features

- Add `commit_changed_files` to check a commit against its first parent or an explicit base, with the same matching options as `pr_changed_files`. [#243]

### Bug Fixes

- `pr_changed_files` checks both paths of renames and works when the clone does not track `origin/<base>`. [#243]

## 7.3.0

### New Features

- Add `notify_skipped_steps` command, so steps skipped with `skip:` or `if_changed:` still report their GitHub commit status. [#251]

### Bug Fixes

- `upload_artifact` and `download_artifact` use the default AWS CLI retries for the NAS, so one failed request no longer makes them fall back to AWS S3. [#264]

## 7.2.0

### New Features

- `upload_artifact` and `download_artifact` use the S3 server on the Synology NAS first when `BUILDKITE_NAS_ARTIFACTS_S3_ENDPOINT`, `BUILDKITE_NAS_ARTIFACTS_S3_ACCESS_KEY_ID` and `BUILDKITE_NAS_ARTIFACTS_S3_SECRET_ACCESS_KEY` are set, as on our macOS agents in MacMiniVault, and AWS S3 only if that fails. This avoids billed S3 egress for large artifacts passed between jobs on the same LAN. [#247]
- `install_gems` fails early and lists the Ruby versions installed on the agent when `rbenv` doesn't have the one `.ruby-version` asks for. [#245]

### Internal Changes

- Merge the Bash and Windows test pipelines into a single `.buildkite/pipeline-tests.yml`, uploaded by one step. [#253]
- This repo's CI only runs a helper's tests when the helper, the helpers it calls or its tests changed, using `if_changed` on each test group. [#252]

## 7.1.1

### Bug Fixes

- `install_gems` adds the installed Homebrew OpenSSL formulae to the cache key on macOS when the `Gemfile.lock` includes the `openssl` gem. The gem links to the OpenSSL it was built against by absolute path, so a cache from a Mac image with `openssl@3` failed to load on one with only `openssl@4`. [#241]

## 7.1.0

### New Features

- Add `restore_swiftpm_cache` and `save_swiftpm_cache`, for builds that resolve Swift packages themselves. They use the same cache as `install_swiftpm_dependencies` without a separate resolve step, and `--artifacts <source-packages-dir>` also caches the binary frameworks that SwiftPM would otherwise download on every build. [#239]
- `install_swiftpm_dependencies` takes the same `--artifacts <source-packages-dir>` option. It resolves the packages into that directory, so the build finds them there, and caches their binary frameworks. [#239]

### Bug Fixes

- `comment_with_dependency_diff` could skip the diff when Gradle files had changed: `grep --quiet` can exit before `git diff` finishes, and under `pipefail` that SIGPIPE read as "no changes". Flagged by the latest ShellCheck (SC2337). [#239]

## 7.0.0

### Breaking Changes

- Remove `git-conceal-unlock` helper, given the tool was never used and is now superseded by `a8c-secrets`. [#235]
- Remove all CocoaPods-related commands, and stop auto-installing CocoaPods dependencies in `lint_localized_strings_format`. [#236]

### Internal Changes

- `setup_azure_trusted_signing` documents why `AZURE_TIMESTAMP_SERVER` needs the `http://` scheme. [#232]

## 6.3.0

### New Features

- Add `checkout_release_branch` command [#223]
- Export `$A8C_CI_TOOLKIT_PLUGIN_DIR`, so steps running in a container can mount the plugin and use its commands [#224]

### Bug Fixes

- `install_a8c-secrets_binary` now retries a failed download instead of giving up on the first one, so a transient hiccup on the GitHub releases CDN no longer fails the job. [#220]

### Internal Changes

- Add a CI integration test that runs `install_a8c-secrets_binary` on real Linux and macOS agents and checks the installed binary runs. [#220]
- Bump the Xcode image used by this repo's own CI from `xcode-15.4` to `xcode-26.6`, and introduce `.buildkite/shared-pipeline-vars` so that version is now defined in a single place. [#222]
- Update Ruby to `3.4.9` in `.ruby-version` and `bundler` to `4.0.18` in `Gemfile.lock` [#228]

## 6.2.0

### New Features

- Add `install_a8c-secrets_binary`, which installs the `a8c-secrets` CLI from a version-pinned release and verifies its SHA-256 against a vendored checksum before installing, so consuming repos stop piping the mutable upstream `install.sh` from `main`. [#218]

### Internal Changes

- Switch all `bin/` and `hooks/` bash scripts from `#!/bin/bash` to `#!/usr/bin/env bash`. [#219]

## 6.1.1

### Internal Changes

- `restore_cache` now fetches from the on-premises Synology NAS before falling back to S3 on the macOS fleet, avoiding billed S3 egress, and annotates the job whenever a restore falls back to S3. [#216]

## 6.1.0

### New Features

- Add support for Windows code signing via Azure Artifacts Signing [#203]

### Internal Changes

- Enhanced error handling in `setup_windows_code_signing.ps1` [#201]

## 6.0.1

### Bug Fixes

- `run_swiftlint` now supports SwiftLint 0.60.0 and above. [#199]

## 6.0.0

### Breaking Changes

- Removed the `prepare_windows_host_for_app_distribution.ps1` script, given what it was installing is now already pre-provisioned in our custom Windows AMI. [#196]
- Removed the scripts to install Python and Windows 10 SDK, given they now come pre-installed in our custom Windows AMI. [#197]
- Removed script to refresh the environment after a Chocolatey install. This functionality is also already available in the custom Windows AMI. [#197]

### New Features

- Add `git-conceal-unlock` helper script to download & install [`git-conceal`](https://github.com/Automattic/git-conceal) if not present, then run `git-conceal unlock`. [#195]

## 5.7.0

### New Features

- The `prepare_windows_host_for_app_distribution.ps1` command for Windows builds will inspect the environment it's running on and skip time consuming steps when running on our custom CI image. [#192]

### Internal Changes

- Improved header comment documentation of `pr_changed_files`. [#191]

## 5.6.0

### New Features

- Add `--config` argument to `run_swiftlint` script to allow specifying custom `.swiftlint.yml` config files and allowing for multiple `--config` arguments [#189]

### Internal Changes

- Windows 10 SDKs are now limited to version 19041 due to availability from Microsoft. [#188]

## 5.5.0

### New Features

- Allow optionally installing Python and additional Visual Studio Build Tools components for native builds during Windows setup [#186]

## 5.4.0

### New Features

- Allow to specify category on `sarif` files upload [#183]

## 5.3.1

### Bug Fixes

- Improve `pr_changed_files` command to run properly on all agents [#179]

## 5.3.0

### Internal Changes

- Update `comment_with_manifest_diff` and `comment_with_dependency_diff` commands with extra `git fetch/pull` calls to make both of them work as expected on all CI environments. [#177]

## 5.2.0

### Internal Changes

- Update `annotate_test_failures` to accept an optional `module` argument to make the `annotation context` module aware. [#175]

## 5.1.3

### Bug Fixes

- Update `comment_with_manifest_diff` command to respect base branch changes prior head branch manifest generation [#173]

## 5.1.2

### Bug Fixes

- Wow, can you believe this? TL;DR list from the Android dependency diff script has now colorful headers! 🎨✨ [#170]

## 5.1.1

### Bug Fixes

- Make `install_gems` account for different C system libraries if `Gemfile.lock` includes `nokogiri` [#149]

## 5.1.0

### New Features

- Add new `comment_with_manifest_diff` command for commenting manifest diff on PRs in Android projects [#164]

## 5.0.0

### Breaking Changes

- `prepare_windows_host_for_node.ps1` has been renamed to `prepare_windows_host_for_app_distribution.ps1` [#144]
- `prepare_windows_host_for_app_distribution.ps1` no longer installs Node.js.
  Clients should use [`nvm-buildkite-plugin`](https://github.com/Automattic/nvm-buildkite-plugin) instead [#144]

### New Features

- Added new command to install Windows 10 SDK on Windows CI machines, `install_windows_10_sdk.ps1` [#144]
- `prepare_windows_host_for_app_distribution.ps1` automatically installs the Windows 10 SDK if version file is found [#144]
- Added new command to run `refreshenv` on Windows preserving the `PATH`, `path_aware_refreshenv.ps1` [#144]

## 4.0.0

### Breaking Changes

- `pr_changed_files` command now uses exit codes by default, with stdout output requiring explicit `--stdout` flag [#151]

## 3.11.0

### New Features

- Add `pr_changed_files` command to detect changes made in a Pull Request [#148]

## 3.10.1

### Bug Fixes

- Do not echo three dashes at the end of restore cache script [#146]

## 3.10.0

### New Features

- Add command to prepare a Windows host to run CI for a Node app [#100]

## 3.9.1

### Bug Fixes

- `Dependency Cache`: Fix Dependency Cache [#138]
- `run_swiftlint`: Error gracefully when `swiftlint_version` is missing in the `.swiftlint.yml` file [#139]

## 3.9.0

### New Features

- `Dependency Cache`: Dependency Cache on CI per Project `[without GRADLE_RO_DEP_CACHE]` [#135]

## 3.8.0

### New Features

- `lint_localized_strings_format` will bypass CocoaPods if a `Podfile.lock` is not found [#136]

## 3.7.1

### Bug Fixes

- Fix logic in our `github_api` helper to auto-detecting the GitHub host [#127] [#128]
- Fix not working SARIF upload on non-PR branches [#124]

## 3.7.0

### New Features

- Add a script for commenting dependencies diff on PRs in Android projects [#120]
- Append summarized list to dependency diff comment [#122]

### Bug Fixes

- Don't require passing owner and repo names to `upload_sarif_to_github` [#121]

## 3.6.2

### Bug Fixes

- Fix passing main branch name when sending sarif file [#118]

## 3.6.1

### Bug Fixes

- Check for $BUILDKITE_PULL_REQUEST = false when uploading sarif file [#116]

### Internal Changes

- Tooling change: Dangermattic setup [#113]

## 3.6.0

### New Features

- Refactor `install_swiftpm_dependencies` to allow specifying `--workspace`/`--project`/`--use-spm` type of project explicitly, and improve implicit/automatic project type detection logic. [#105]
- Introduce a command for uploading .sarif files to GitHub's registry [#111]

### Bug Fixes

- Make sure `install_swiftpm_dependencies` uses the correct `Package.resolved` file (`.xcworkspace` vs `.xcodeproj/project.xcworkspace`). [#105]

## 3.5.1

### Bug Fixes

 - Fix an issue in `annotate_test_failures` when test cases had apostrophes in their name. [#106]

## 3.5.0

### New Features

- Introduce `merge_junit_reports` script. [#103]

## 3.4.2

### Bug Fixes

- Fix `hash_directory` helper, and make it portable (Mac+Linux). [#95]

## 3.4.1

### Bug Fixes

- Fix for the unbound variable error seen on `run_swiftlint`. [#92]

## 3.4.0

### Internal Changes

- Restrict the possible `run_swiftlint` command arguments to "--strict" and "--lenient". [#90]
- Update `swiftlint_version` RegExp to check for top-level node. [#89]

## 3.3.0

### New Features

- Make `publish_private_pod` support `--allow-warnings`. [#86]

### Internal Changes

- Fixed Ruby, RuboCop and RSpec versions on CI. [#88]

## 3.2.2

### Bug Fixes

 - Fix crash in recent update of the `publish_pod` implementation — 2nd attempt. [#85]

## 3.2.1

### Bug Fixes

 - Fix crash in recent update of the `publish_pod` implementation. [#84]

## 3.2.0

### New Features

 - Make `validate_podspec` support `--allow-warnings`, `--sources=…`, `--private`, `--include-podspecs=…` and `--external-podspecs=…` flags that it will forward to the `pod lib lint` call. `--include-podspecs=*.podspec` is also now added by default if not provided explicitly. [#82]
 - Make `publish_pod` support `--allow-warnings` and `--synchronous` flags that it will forward to the `pod trunk push` call. This is especially useful for repos containing multiple, co-dependant podspecs to publish at the same time, to avoid issues with CDN propagation delays. [#82]

## 3.1.0

### New Features

- Added `run_swiftlint` command. It will use the project's SwiftLint version defined in `.swiftlint.yml` property `swiftlint_version` to run the right SwiftLint version via Docker, reporting the warnings/errors as Buildkite annotations.

## 3.0.1

### Internal Changes

- Fix an issue where `validate_podspec` and `publish_pod` fail on Xcode 15.0.1 if the pod has a dependency which targets iOS version older than 13. [#78]

## 3.0.0

### Breaking Changes

- `nvm_install` utility is removed. See [MIGRATION.md](./MIGRATION.md#from-200-to-300) for details. [#73]

### Bug Fixes

 - Fix issue in `annotate_test_failures` where the error details' XML node could sometimes be `nil`. [#76]
 - Make `install_swiftpm_dependencies` use `-onlyUsePackageVersionsFromResolvedFile` flag, to prevent `Package.resolved` from being modified on CI. [#75]

### Internal Changes

- Refine message in `annotate_test_failures` when configuration for optional Slack reporting is missing. [#74]

## 2.18.2

### Bug Fixes

- Ensure that `install_gems` doesn't restore a macOS cache on Linux build machines. [#69]
- Ensure that `install_gems` uses the correct ruby version in its `CACHE_KEY` in all cases. [#70]

## 2.18.1

### Bug Fixes

- Fix an issue with `annotate_test_failures` on CI steps that are using the `parallelism` attribute. [#67]

## 2.18.0

### Bug Fixes

- `annotate_test_failures` no longer prints an empty `<code>` box when reporting a `failure` with no extra `details`. [#63]
- `annotate_test_failures` is now able to remove annotations on successful step retry _even if_ the step label contains special characters. [#65]

## 2.17.0

### New Features

- When `install_cocoapods` fails because `Podfile.lock` changed in CI, it now prints a diff of the changes. [#59]
- Update `annotate_test_failures` to be able to send Slack Notification when there are failures. [#60]

### Bug Fixes

- Fix the `annotate_test_failures` to include test cases with error nodes in the failures list. [#58]

## 2.16.0

### New Features

- Add a new `github_api` utlity to make API requests to GitHub.com or Github Enterprise instances. [#51]
- Extend the `comment_on_pr` utility to update or delete the existing comment. [#51]

### Bug Fixes

- Prevent `annotate_test_failures` to print a misleading red error message when trying to remove previous annotation. [#50]

### Internal Changes

- Added this changelog file. [#49]
- Re-implement the `comment_on_pr` utility to use `curl` instead of `gh`. [#51]
