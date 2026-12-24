# CI Toolkit Buildkite Plugin

A library of commonly used commands for your CI builds.

## Example

For a directory structure that looks like:

```
my-project/
├── node_modules/
├── package.json
├── package-lock.json

```

Add the following to your `pipeline.yml`:

```yml
steps:
  - command: |
      # To persist the cache
      save_cache node_modules/ $(hash_file package-lock.json)

      # To restore the cache, if present
      restore_cache $(hash_file package-lock.json)

    plugins:
      - automattic/a8c-ci-toolkit#8.4.0:
          bucket: a8c-ci-cache # optional
```

Don't forget to verify what [the latest release](https://github.com/Automattic/a8c-ci-toolkit-buildkite-plugin/releases/latest) is and use that value instead of `8.4.0`.

## Configuration

### `bucket` (Optional, string)

The name of the S3 bucket to fallback to if the `CACHE_BUCKET_NAME` environment variable is not set in the CI host. Used by `save_cache` and `restore_cache`.

## Using the commands inside a Docker container

The commands are made available by adding this plugin's `bin/` directory to the `$PATH` of the CI job. A step that runs its command inside a container — via the [`docker` plugin](https://github.com/buildkite-plugins/docker-buildkite-plugin), say — doesn't get them, because the plugin's files live on the agent host rather than in the image.

For those steps, this plugin exports `$A8C_CI_TOOLKIT_PLUGIN_DIR`, the absolute path to its own checkout on the host. Mount that into the container and put its `bin/` on the `$PATH` there:

```yml
steps:
  - command: |
      export PATH="$$PATH:/a8c-ci-toolkit/bin"

      checkout_release_branch "$RELEASE_VERSION"
    plugins:
      - automattic/a8c-ci-toolkit#8.4.0
      - docker#v5.13.0:
          image: node:22-bookworm
          expand-volume-vars: true
          volumes:
            - "$$A8C_CI_TOOLKIT_PLUGIN_DIR:/a8c-ci-toolkit:ro"
```

Three things make that work:

- Listing this plugin alongside `docker`. Every plugin's `environment` hook runs before any plugin's `command` hook, so the variable is exported before the `docker` plugin assembles its `docker run` arguments — whichever order the two are listed in.
- `expand-volume-vars: true`, without which the `docker` plugin passes the `volumes` entry through verbatim instead of interpolating the variable.
- The `$$` in both `$$A8C_CI_TOOLKIT_PLUGIN_DIR` and `$$PATH`. A single `$` is resolved when the pipeline is uploaded, where neither variable has a value yet; `$$` defers it to when the job runs. Note that this is only needed if you write that line directly in the `.yml`; if instead your `command:` calls a dedicated `.sh` script you can do `export PATH=$PATH:/a8c-ci-toolkit/bin` in that `.sh` file instead of in the `.yml` and avoid the need for the `$$` escape.

Only the commands whose dependencies the image provides will work, of course — `checkout_release_branch` needs `bash` and `git` inside the container, for instance.

## Reviewing shipped credential findings

`scan_shipped_secrets` reports the detector, a 16-character SHA-256 prefix, and the path in the shipped app. An exit of 2 means the scan was incomplete. A baseline entry cannot clear it. For example, a password-protected resource must be made scannable, replaced, or removed from the shipped app.

On Android, pass the release APK or AAB directly. The scanner uses the system Info-ZIP `unzip` and `zip` commands to read the package and Android SDK Build Tools’ `aapt2` to decode compiled manifests and resources. It also checks DEX strings, assets and native libraries. For bundles it scans the modules, including dynamic features and asset packs. The scan excludes store-only files such as ProGuard mappings under `BUNDLE-METADATA/`.

For resource tables, compiled XML and manifests, the scanner checks each string for standalone credentials and keeps the full resource dump for detectors that need nearby keywords. Assets go through the same TruffleHog filesystem scan as on Apple.

DEX scanning reads literals and printable byte sequences. A detector that needs a nearby keyword can miss a value when the compiler stores the two far apart. The prototype supports DEX versions 035 and 037–040. It reports an incomplete scan for other versions.

```sh
scan_shipped_secrets --baseline .buildkite/shipped-secrets-baseline.yml app-release.apk app-release.aab
```

When scanning several inputs, the report groups findings by input. Path rules match the path inside each package and apply to every input. Prefer a digest for a specific value, especially in DEX files or resources whose names can change between builds.

To investigate a finding, start with the reported path in your own build and trace the resource or build setting back to its source. For a single-part string in a plist, hash a candidate field locally. This example reads the file directly and prints only the digest. Substitute your file path and field name, then compare the result with the finding.

```sh
python3 - path/to/GoogleService-Info.plist API_KEY <<'PYTHON'
import hashlib, plistlib, sys

with open(sys.argv[1], "rb") as source:
    fmt = plistlib.FMT_BINARY if source.peek(8).startswith(b"bplist00") else plistlib.FMT_XML
    value = plistlib.load(source, fmt=fmt)[sys.argv[2]]
print(hashlib.sha256(value.encode("utf-8")).hexdigest()[:16])
PYTHON
```

For multi-part detectors the digest uses TruffleHog’s combined `RawV2` value when available. Hashing a client ID alone will give a different result. If the origin is uncertain, replace the candidate in a local build with a synthetic value and rescan the artifact to confirm which finding changes. Keep raw values out of CI logs, PRs, and baselines.

The toolkit checks complete text lines and strings extracted from binaries, property lists and compiled Android resources. `BareHexKey` matches 32 to 64 hex characters with at least eight distinct digits, ignoring case. This filters out padding but can also miss keys with fewer distinct digits. A match can be a build hash or record ID. A `URLWithCredentials` digest covers the entire HTTP(S) URL, including its path. TruffleHog also inspects nested archives and encoded content. Values available only through those decoders are subject to the engine’s chunk boundaries.

The Zendesk-shaped detector is a heuristic. A finding can be a symbol or a build identifier. Approve an exact detector and digest only after identifying the value and recording why it is safe to ship. When upgrading the toolkit or TruffleHog, rescan representative release artifacts against the existing baseline and review changes before updating approvals.

A file can hold many credential-shaped values that are not credentials, such as a list of record IDs. Rather than one entry per value, a `path` entry approves every finding of its detector in files matching a glob, where `**/` matches any directories so one pattern covers the archive, the `.ipa` and the `.pkg`. The scan reports how many findings each `path` entry approved. A `path` entry is a blind spot: a real key added to that file passes. Use one only after the app's team confirms what the file holds, and list in `except` the digests of credentials the file must never contain, such as the app's own keys. A digest entry still approves its value anywhere, including in a file where a `path` entry excepts it.

Each baseline entry requires `detector`, `reason`, and either `digest` or `path`. Only a `path` entry can also specify `except`. Hex digests are case-insensitive. Unknown fields stop the scan with exit code 2.

## Checking changed files

[`pr_changed_files`](bin/pr_changed_files) checks a Buildkite PR against its merge base.
[`check_changed_files`](bin/check_changed_files) checks `HEAD` against its first parent,
or an explicit `--commit` / `--base`. See their script headers for options and matching rules.

Run [`buildkite_diff_base`](bin/buildkite_diff_base) once at pipeline upload
and reuse the result with `check_changed_files --base` for each job. Keep your
pipeline selection and file patterns in the app.

```bash
# In .buildkite/shared-pipeline-vars, after checking that skips are allowed
SKIP_BUILD=false
SKIP_LINT=false
if base=$(buildkite_diff_base) &&
   check_changed_files --base "$base"; then
  if check_changed_files --base "$base" --all-match 'docs/*' 'README.md'; then
    SKIP_BUILD='Only docs changed'
  fi
  if swift=$(check_changed_files --base "$base" --stdout --any-match '*.swift') && [[ "$swift" == false ]]; then
    SKIP_LINT='No Swift changes'
  fi
fi
export SKIP_BUILD SKIP_LINT
```

The first `check_changed_files` makes sure the diff is nonempty. Without it,
`--any-match` would also report `false` for an empty diff.

When checking files, `pr_changed_files` and `check_changed_files` return 0 for a
match, 1 for no match and 255 on error. Use `--stdout` to distinguish `false`
from an error. Both `true` and `false` exit 0. Errors still exit 255 with no output
on stdout.

### Why read the webhook for pushes?

For PRs, `pr_changed_files` fetches the branch named by
`BUILDKITE_PULL_REQUEST_BASE_BRANCH` and finds its merge base with `HEAD`.
It doesn't need the webhook payload.

On the default branch, [`BUILDKITE_COMMIT`](https://buildkite.com/docs/pipelines/configure/environment-variables#BUILDKITE_COMMIT)
tells us where the push ended. Git history alone can't tell us which commits
arrived together. We use `jq` to read the branch's previous tip from the
`before` field in [GitHub's push payload](https://docs.github.com/en/webhooks/webhook-events-and-payloads#push).

Suppose the history is `A → B → C`. Commit `B` changes `app.swift` and `C`
only edits `README.md`. In both cases below, `HEAD^1` is `B`.

| What arrived in this push | `before` | Files CI checks |
| --- | --- | --- |
| `B` and `C` together | `A` | `app.swift` and `README.md` |
| Just `C` | `B` | `README.md` |

Using `HEAD^1` would miss the app change in the first case. If we can't
verify the push range, we run all checks.

### Full builds and recovery

- Set `CI_FULL_BUILD=1` to disable file-based skips on any build. This takes
  precedence over `CI_CHANGED_FILES_BASE`.
- For a manual, API or triggered build on the default branch, set
  `CI_CHANGED_FILES_BASE` to a known-good ancestor available in the checkout
  to check everything since then. Otherwise these builds run in full.
  Webhooks ignore this setting. Tags and scheduled builds always run in full.

The helper does not inspect earlier builds or commit messages. If a previous
push was skipped, failed or was canceled, use a full run or an explicit base
to include its changes.

## Developing

To run the linter and tests:

```shell
make lint
make test
```

## Contributing

1. Fork the repo
2. Make the changes
3. Run the tests
4. Commit and push your changes
5. Send a pull request

## Releasing

1. Make a PR to update references of the version number in this `README.md` and to update the `CHANGELOG.md` according to the `<!-- instructions -->` to prepare it for a new release.
2. Merge the PR
3. Create a new GitHub Release, named after the new version number, and pasting the content of the `CHANGELOG.md` section corresponding to the new version as description. This will have the side effect of creating a `git tag` too, which is all we need for the new version to be available.
