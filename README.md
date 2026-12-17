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
      - automattic/a8c-ci-toolkit#8.3.1:
          bucket: a8c-ci-cache # optional
```

Don't forget to verify what [the latest release](https://github.com/Automattic/a8c-ci-toolkit-buildkite-plugin/releases/latest) is and use that value instead of `8.3.1`.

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
      - automattic/a8c-ci-toolkit#8.3.1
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

For trunk builds, the default does **not** cover earlier commits from a multi-commit push
or rebase merge, or from a previous build that was skipped, canceled or failed. The next
build could skip jobs for changes that remain untested or failing. Supply a `--base`
covering those changes, or run jobs without skipping.

Both commands return 0 when the condition holds (any files changed, or the requested
patterns matched), 1 when it doesn't, and 255 on errors. `--stdout` prints `true`/`false`
and exits 0 for either result; errors still exit 255 with no stdout. Skip only on the
expected result, so errors leave the job running:

```bash
# Skip only when every changed path is known to be irrelevant to this job.
if check_changed_files --all-match 'docs/*' 'README.md'; then
  exit 0
fi

# With --any-match, only status 1 means no relevant changes. `if ! ...` also
# catches errors, so it isn't safe for deciding whether to skip.
result=0
pr_changed_files --any-match 'src/*' || result=$?
if [[ "$result" -eq 1 ]]; then
  exit 0
fi
# Continue with the job on a match or an error.
```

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
